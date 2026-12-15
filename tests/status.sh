#!/usr/bin/env bash
# Runs `gh pr-review status` against a stub gh: which PRs, batching, whose turn, labels, hidden PRs, the JSON contract,
# the table, failures, -u and the review worktree. The rounds of a PR must be the ones `rounds --json` gives.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stub: it only ever sees its own dummy tokens.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
stub=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
unset XDG_STATE_HOME GH_PR_REVIEW_STATE

# The stub gh, its test data, setup, status, config and pr_state: tests/lib/status-stub.sh.
# shellcheck source=/dev/null # tests/lib/status-stub.sh, linted on its own
source "$root/tests/lib/status-stub.sh"
status_stub_init
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n' "$out" | sed 's/^/     | /'
		sed 's/^/     ! /' "$stub/err"
		fail=1
	fi
}
# The state folder below its root, without status's cache.
tree() { find "$stub/state" -mindepth 1 ! -name status-cache.json -exec ls -ld {} + | sort; }
turn() { jq -r --arg k "github.com/o/r#$1" '.prs[] | select(.key == $k) | "\(.turn.who): \(.turn.reason)"' <<<"$out"; }
field() { jq -c --arg k "github.com/o/r#$1" ".prs[] | select(.key == \$k) | $2" <<<"$out"; }
# The table's ↳ line of a PR, without its next action (the line's first note).
notes() { grep -A1 "o/r#$1 " <<<"$out" | tail -1 | tr -s " " | sed -E 's/^ ↳ [^·]+ · / ↳ /'; }

# ── Which PRs ──
setup '[pr(40; {roles: ["author", "reviewed"]}), pr(41; bob + {roles: ["reviewer", "reviewed"]}),
	pr(42; bob + {roles: ["reviewed"]})]'
status --json
expect "selection: runs" '[[ $rc == 0 ]]'
want="[[\"40\",[\"author\",\"reviewed\"]],[\"41\",[\"reviewer\",\"reviewed\"]],[\"42\",[\"reviewed\"]]]"
expect "selection: each PR once, with its roles" \
	'[[ $(jq -c "[.prs[] | [(.key | sub(\".*#\"; \"\")), .roles]] | sort" <<<"$out") == "$want" ]]'
expect "selection: one search per role, open PRs only" \
	'[[ $(grep -c "is:pr is:open archived:false author:me " "$stub/calls.log") == 1 &&
		$(grep -c "user-review-requested:me " "$stub/calls.log") == 1 &&
		$(grep -c "reviewed-by:me " "$stub/calls.log") == 1 ]]'
expect "selection: calls: gh auth status, the token, 3 searches, 1 batch" \
	'[[ $(wc -l <"$stub/calls.log") -eq 6 && $(grep -c "^auth status --json hosts " "$stub/calls.log") == 1 ]]'

# ── Review requests: only the direct ones; one asked of a team I am in is not mine ──
setup '[pr(43; bob + {roles: ["team"], reviewRequests: {nodes: [{requestedReviewer: {slug: "core"}}]}}),
	pr(44; bob + {roles: ["team", "reviewed"], reviewRequests: {nodes: [{requestedReviewer: {slug: "core"}}]},
		reviews: {nodes: [rv("me"; "COMMENTED"; 60)]}}),
	pr(45; bob + {roles: ["reviewer"]})]'
status --json
expect "team request: the search asks for direct requests only" \
	'[[ $(grep -c "is:pr is:open archived:false user-review-requested:me " "$stub/calls.log") == 1 &&
		$(grep -c " review-requested:" "$stub/calls.log") == 0 ]]'
expect "team request: a PR asked of my team only is not listed" '[[ $rc == 0 && -z $(field 43 .key) ]]'
expect "team request: one I reviewed is listed as reviewed, and not my turn" \
	'[[ $(field 44 .roles) == "[\"reviewed\"]" && $(turn 44) == "others: waiting on a review from core" ]]'
expect "team request (control): a direct request is mine" \
	'[[ $(field 45 .roles) == "[\"reviewer\"]" && $(turn 45) == "me: review requested" ]]'

# ── Batching ──
setup '[range(1; 46) | pr(100 + .; {})]'
status --json
expect "batching: 45 PRs in 3 queries of at most 20" \
	'[[ $rc == 0 && $(jq ".prs | length" <<<"$out") == 45 && $(grep -c "graphql.*--input" "$stub/calls.log") == 3 ]]'

# ── Whose turn and labels ──
setup '[pr(1; {commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "FAILURE"}}}]}}),
	pr(2; {commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "ERROR"}}}]}}),
	pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}}),
	pr(4; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]},
		commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "FAILURE"}}}]}}),
	pr(5; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 2; "no"), rv("bob"; "APPROVED"; 20)]}}),
	pr(6; bob + {roles: ["reviewer"]}),
	pr(7; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 60)]}}),
	pr(8; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 24) + on(8)]}}),
	pr(9; {reviews: {nodes: [rv("carol"; "COMMENTED"; 24)]}}),
	pr(10; {reviews: {nodes: [rv("carol"; "COMMENTED"; 60)]}}),
	pr(11; {comments: {nodes: [{createdAt: ago(24), body: "hm", author: {__typename: "User", login: "carol"}}]}}),
	pr(12; {reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "head12"}}]}}),
	pr(13; bob + {roles: ["reviewed"], reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "head13"}}]}}),
	pr(14; bob + {roles: ["reviewed"], reviews: {nodes: [round(24; 0; "no") + on(14)]}}),
	pr(15; {reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]}}),
	pr(16; {isDraft: true}),
	pr(17; bob + {roles: ["reviewed"],
		reviews: {nodes: [round(24; 1; "no") + {state: "CHANGES_REQUESTED", commit: {oid: "head17"}}]}}),
	pr(18; {reviews: {nodes: [rv("copilot"; "COMMENTED"; 24) + {author: {__typename: "Bot", login: "copilot"}}]}}),
	pr(19; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [rv("me"; "APPROVED"; 24) + on(19)]}}),
	pr(20; {additions: 900, reviews: {nodes: [round(60; 2; "no")]}}),
	pr(21; bob + {roles: ["reviewed"],
		reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 30), rv("me"; "COMMENTED"; 24) + on(21)]}}),
	pr(22; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 30), rv("me"; "APPROVED"; 24) + on(22)]}}),
	pr(23; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "DISMISSED"; 30), rv("me"; "COMMENTED"; 24) + on(23)]}}),
	pr(24; bob + {roles: ["reviewed"],
		reviews: {nodes: [round(30; 1; "no") + {state: "CHANGES_REQUESTED"}, rv("me"; "COMMENTED"; 24) + on(24)]}}),
	pr(25; bob + {roles: ["reviewed"],
		reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 60), rv("me"; "COMMENTED"; 24) + on(25)]}}),
	pr(26; bob + {roles: ["reviewed"], reviewDecision: "REVIEW_REQUIRED",
		reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]},
		reviews: {nodes: [rv("me"; "APPROVED"; 24) + on(26)
			+ {body: gen(marker(1; "yes-with-fixes") + {ready_overridden: false})}]}}),
	pr(27; bob + {roles: ["reviewed"], reviewDecision: "APPROVED",
		reviews: {nodes: [rv("me"; "APPROVED"; 24) + on(27)
			+ {body: gen(marker(1; "yes-with-fixes") + {ready_overridden: false})}]}}),
	pr(28; bob + {roles: ["reviewed"], reviewDecision: "REVIEW_REQUIRED",
		reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]},
		reviews: {nodes: [rv("me"; "APPROVED"; 30) + on(28)
			+ {body: gen(marker(1; "yes-with-fixes") + {ready_overridden: false})},
			rv("ann"; "APPROVED"; 24) + {body: gen(marker(0; "yes") + {round: 2, ready_overridden: false})}]}}),
	pr(29; bob + {roles: ["reviewed"], reviewDecision: "REVIEW_REQUIRED",
		reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]},
		reviews: {nodes: [rv("me"; "APPROVED"; 30) + on(29)
			+ {body: gen(marker(1; "yes-with-fixes") + {ready_overridden: false})},
			rv("ann"; "COMMENTED"; 24) + {body: gen(marker(2; "no") + {round: 2, ready_overridden: false})}]}}),
	pr(30; bob + {roles: ["reviewed"], reviewDecision: "REVIEW_REQUIRED",
		reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]},
		reviews: {nodes: [rv("me"; "COMMENTED"; 30) + {body: gen(marker(1; "no") + {ready_overridden: false}),
				commit: {oid: "head30"}},
			rv("ann"; "APPROVED"; 24) + {body: gen(marker(0; "yes") + {round: 2, ready_overridden: false})}]}})]'
status --json
expect "turn: runs" '[[ $rc == 0 && $(jq ".prs | length" <<<"$out") == 30 ]]'
while IFS='~' read -r n want; do
	expect "turn: #$n is $want" '[[ $(turn "$n") == "$want" ]]'
done <<'T'
1~me: checks fail
2~me: checks fail
3~merge: approved by bob · checks green
4~me: checks fail
5~me: bob reviewed after your last push
6~me: review requested
7~me: review requested again after a push
8~author: you asked for changes
9~me: carol reviewed after your last push
10~others: waiting on others
11~me: carol commented after your last push
12~me: round 1 after your last push
13~author: you left 2 open findings in round 1
14~others: waiting on others
15~others: waiting on a review from dave
16~others: draft
17~author: you asked for changes in round 1
18~others: waiting on others
19~others: waiting on others
20~others: waiting on others
21~author: you asked for changes
22~others: waiting on others
23~others: waiting on others
24~author: you asked for changes in round 1
25~author: you asked for changes
26~others: waiting on a review from dave
27~merge: approved by me · checks green
28~others: waiting on a review from dave
29~others: waiting on a review from dave
30~author: you left 1 open finding in round 1
T
next() { jq -r --arg k "github.com/o/r#$1" '.prs[] | select(.key == $k) | "\(.next.stage) \(.next.action): \(.next.text)"' \
	<<<"$out"; }
while IFS='~' read -r n want; do
	expect "next: #$n is $want" '[[ $(next "$n") == "$want" ]]'
done <<'T'
1~now fix-checks: Fix the checks
2~now fix-checks: Fix the checks
3~now merge: Merge
4~now fix-checks: Fix the checks
5~now merge: Merge
6~now review: Review
7~now review: Review again
8~wait author: On bob: you asked for changes
9~now answer: Answer carol
10~hand find-reviewer: Find a reviewer
11~now answer: Answer carol
12~now fix-findings: Fix 2 findings (round 1)
13~wait author: On bob: 2 open findings (round 1)
14~wait others: Waiting on others
15~wait review: Waiting on dave
16~now draft: Finish the draft
17~wait author: On bob: you asked for changes
18~hand find-reviewer: Find a reviewer
19~wait others: Waiting on others
20~now round: Run round 2
21~wait author: On bob: you asked for changes
22~wait others: Waiting on others
23~wait others: Waiting on others
24~wait author: On bob: you asked for changes
25~wait author: On bob: you asked for changes
26~wait review: Waiting on dave
27~wait author-merge: bob to merge
28~wait review: Waiting on dave
29~wait review: Waiting on dave
30~wait author: On bob: 1 open finding (round 1)
T
expect "next since: the event that decided it (the push, the round, the review), else null" \
	'[[ $(jq -r ".[\"P12\"].reviews.nodes[0].submittedAt" "$stub/prs.json") == $(field 12 .next.since | jq -r .) &&
		$(jq -r ".[\"P9\"].reviews.nodes[0].submittedAt" "$stub/prs.json") == $(field 9 .next.since | jq -r .) &&
		$(jq -r ".[\"P20\"].commits.nodes[0].commit.committedDate" "$stub/prs.json") == $(field 20 .next.since | jq -r .) &&
		$(field 14 .next.since) == null ]]'
expect "turn event: checks and review requests follow the head; reviews and comments follow their activity" \
	'[[ $(field 1 ".turn.event | fromjson") == "[\"checks\",\"head1\"]" &&
		$(field 6 ".turn.event | fromjson") == "[\"request\",\"head6\"]" &&
		$(field 9 ".turn.event | fromjson | .[1].what") == "\"carol reviewed\"" &&
		$(field 11 ".turn.event | fromjson | .[1].what") == "\"carol commented\"" &&
		$(field 12 ".turn.event | fromjson | .[1].what") == "\"round 1\"" && $(field 8 .turn.event) == null ]]'
while IFS='~' read -r n want; do
	expect "label: #$n is $want" '[[ $(field "$n" "[.label, (.rounds | length), (.loop_check != null)]") == "$want" ]]'
done <<'T'
3~["ready",1,true]
12~["early",1,true]
6~["new",0,false]
9~["in-review",0,false]
18~["new",0,false]
T
expect "head: the head commit (headRefOid)" '[[ $(field 6 .head) == "\"head6\"" && $(field 12 .head) == "\"head12\"" ]]'
expect "flags: from the loop rules" '[[ $(field 20 .flags) == "[\"too-big\"]" && $(field 12 .flags) == "[]" ]]'
want="[{\"open\":0,\"outdated_unresolved\":0,\"resolved\":0},null,null,null,0]"
expect "threads, worktree and the 4c fields" \
	'[[ $(field 1 "[.threads, .worktree, .restart_of, .superseded_by, .shepherd_pending]") == "$want" ]]'

# ── The JSON contract (dash/src/model.rs): every field and its type ──
contract='
def str: type == "string"; def num: type == "number"; def opt(f): . == null or f;
def time: str and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
(keys == ["accounts", "gc_candidates", "generated_at", "hidden", "lanes", "prs", "schema"]) and .schema == 1
and all(.lanes[]; keys == ["hold", "name"] and (.name | str)
	and (.hold | opt(keys == ["note", "since"] and all(.[]; opt(str)))))
and (.generated_at | time) and (.gc_candidates | opt(num))
and (.hidden | keys == ["bots", "ignored", "stale"] and all(.[]; num))
and all(.accounts[]; keys == ["error", "host", "ok", "user"] and (.host | str) and (.user | opt(str))
	and (.ok | type == "boolean") and (.error | opt(str)))
and all(.prs[];
	keys == ["account", "author", "checks", "created_at", "draft", "flags", "head", "hold", "key", "label", "lane",
		"loop_check", "next", "restart_of", "roles", "rounds", "shepherd_pending", "size", "superseded_by", "threads",
		"title", "turn", "updated_at", "url", "worktree"]
	and (.hold | opt(keys == ["lane", "note", "since"] and all(.[]; opt(str)))) and (.lane | opt(str))
	and (.key | test("^[^/]+/[^/]+/[^/]+#[0-9]+$")) and all(.url, .title, .author, .account; str) and (.head | opt(str))
	and (.roles | all(.[]; . == "author" or . == "reviewer" or . == "reviewed")) and (.draft | type == "boolean")
	and (.checks | opt(str)) and (.size | keys == ["additions", "deletions", "files"] and all(.[]; num))
	and (.created_at | time) and (.updated_at | time)
	and (.turn | (.who | IN("me", "author", "merge", "others")) and (.reason | str)
		and if .who == "me" then keys == ["event", "reason", "who"] and (.event | str)
		else keys == ["reason", "who"] end)
	and (.next | keys == ["action", "since", "stage", "text"] and (.stage | IN("now", "hand", "wait"))
		and (.action | str) and (.text | str) and (.since | opt(time)))
	and (.label | IN("ready", "early", "converging", "nit-loop", "churning", "unknown", "new", "in-review", "stale"))
	and (.flags | all(.[]; str))
	and all(.rounds[]; keys == ["approach", "at", "blocking", "code_review", "critical", "head", "important", "minor",
		"ready", "round", "source"] and (.round | num) and (.at | opt(time)) and (.head | opt(str))
		and (.code_review | type == "boolean") and all(.critical, .important, .minor, .blocking; opt(num))
		and all(.approach, .ready, .source; opt(str)))
	and (.threads | keys == ["open", "outdated_unresolved", "resolved"] and all(.[]; num))
	and all(.restart_of, .superseded_by, .worktree; opt(str)) and (.shepherd_pending | num)
	and (.loop_check | opt(keys == ["decision", "flags", "label", "labels", "next_round", "reason", "series",
		"suggestion"])))'
expect "--json: every field has the contract's type" '[[ $(jq "$contract" <<<"$out") == true ]]'
expect "--json: stdout is the JSON alone" '[[ $(jq -s length <<<"$out") == 1 && ! -s "$stub/err" ]]'

# ── shepherd_pending: the PR's pending shepherd proposals (lib/shepherd.sh) ──
mkdir -p "$stub/state/github.com/o/r/1/shepherd"
for s in pending:a pending:b rejected:c; do
	echo "{\"id\": \"${s#*:}\", \"state\": \"${s%:*}\", \"pr\": {\"key\": \"github.com/O/r#1\"}}" \
		>"$stub/state/github.com/o/r/1/shepherd/${s#*:}.json"
done
status --json
expect "shepherd_pending: the pending proposals of the PR, by its key in any case" \
	'[[ $rc == 0 && $(field 1 .shepherd_pending) == 2 && $(field 12 .shepherd_pending) == 0 ]]'
rm -rf "$stub/state/github.com/o/r/1/shepherd"
status --json

# ── The table ──
json=$out
status
header=$(head -1 <<<"$out" | tr -s ' ')
expect "table: the columns" '[[ $header == "NEXT PR LABEL ROUNDS BLOCKING APPROACH SIZE AGE TITLE" ]]'
want="$(jq -r "[.prs[].key | sub(\"^github\\\\.com/\"; \"\")] | join(\",\")" <<<"$json")"
expect "table: the rows in the JSON order" \
	'[[ $(awk "NR > 1 && \$1 != \"↳\" {print \$2}" <<<"$out" | paste -sd, -) == "$want" ]]'
expect "table: now, hand, then wait, each by Churning, Nit loop, Converging, Early, Ready and the rest" \
	'[[ $(jq -L "$root/lib" "include \"status\"; [.prs[] | [(.next.stage | status_stage_rank), (.label | status_rank)]]
		| . == sort and .[0][0] == 0 and .[-1][0] == 2" <<<"$json") == true ]]'
expect "table: a row" '[[ $(grep "o/r#12 " <<<"$out" | tr -s " ") == "now o/r#12 Early 1 2 sound 12 3f 3d PR 12" ]]'
expect "table: the next action and the flags on a ↳ line under their row" \
	'[[ $(grep -A1 "o/r#20 " <<<"$out" | tail -1 | tr -s " ") == " ↳ Run round 2 · too-big" ]]'
expect "table: no hidden line when nothing is hidden" '[[ $(tail -1 <<<"$out") != *hidden* ]]'

# ── The next action: review threads, review requests, bots, rethinks and my own rounds ──
# A round reviewed the PR's head when its review's commit is the head (head<N>): round()'s is c<hours>, another commit,
# unless a case sets it; #68 is a round posted after the push on an older commit (a push while it ran), and #75 the
# same on another's PR, by me; #77 too, after my approval of the head; #78's stop may be lifted by thread replies
# status did not read (more than its last 10), #81's by threads it did not read (more than 100); #79 asks me again
# after my review of the head and before my round on an older head posted; #80's change request stood at the push;
# #82's review of mine came after the push, on the older head (a page open from before it); #83's round made the change
# request after the push, #84's review (no round) the same, #85's round and then review both.
setup 'def who($l): {__typename: "User", login: $l};
	def thread($started; $latest; $h): {isResolved: false, isOutdated: false,
		started: {nodes: [{author: who($started)}]}, latest: {nodes: [{createdAt: ago($h), author: $latest}]}};
	def asked($l; $h): {createdAt: ago($h), requestedReviewer: {login: $l}};
	[pr(50; {reviewThreads: {nodes: [thread("carol"; who("carol"); 50)]}}),
	pr(51; {reviewThreads: {nodes: [thread("carol"; who("me"); 50)]}}),
	pr(52; {reviewThreads: {nodes: [thread("carol"; who("carol"); 50) + {isResolved: true}]}}),
	pr(53; {reviewThreads: {nodes: [thread("carol"; who("carol"); 50) + {isOutdated: true}]}}),
	pr(54; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 24) + on(54)]},
		reviewThreads: {nodes: [thread("me"; who("bob"); 20), thread("me"; who("bob"); 10)]}}),
	pr(55; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 24) + on(55)]},
		reviewThreads: {nodes: [thread("carol"; who("bob"); 20)]}}),
	pr(56; {reviews: {nodes: [rv("carol"; "CHANGES_REQUESTED"; 60)]}}),
	pr(57; {reviews: {nodes: [rv("carol"; "CHANGES_REQUESTED"; 60)]},
		reviewRequests: {nodes: [{requestedReviewer: {__typename: "User", login: "carol"}}]},
		timelineItems: {nodes: [asked("carol"; 70), asked("carol"; 10)]}}),
	pr(58; {reviewRequests: {nodes: [{requestedReviewer: {__typename: "Bot", login: "copilot"}}]}}),
	pr(59; {reviews: {nodes: [rv("me"; "COMMENTED"; 24)
		+ {body: gen(marker(0; "no") + {code_review: false, approach: "rethink"}), commit: {oid: "head59"}}]}}),
	pr(60; {reviews: {nodes: [round(60; 0; "yes")]}}),
	pr(61; {isDraft: true, reviews: {nodes: [round(24; 0; "yes")]}}),
	pr(62; {reviewDecision: "APPROVED", reviews: {nodes: [rv("bob"; "APPROVED"; 20)]},
		commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "PENDING"}}}]}}),
	pr(63; {reviews: {nodes: [rv("me"; "COMMENTED"; 24)
		+ {body: gen(marker(2; "yes-with-fixes") + {ready_overridden: false})}]}}),
	pr(64; bob + {roles: ["reviewer"], timelineItems: {nodes: [asked("me"; 5)]}}),
	pr(65; bob + {roles: ["reviewed"], reviews: {nodes: [round(60; 2; "no")]}}),
	pr(66; {reviewRequests: {nodes: [{requestedReviewer: {__typename: "User", login: "dave"}},
			{requestedReviewer: {__typename: "Team", slug: "core"}}]},
		timelineItems: {nodes: [asked("dave"; 30), asked("dave"; 10), asked("core"; 20)]}}),
	pr(67; {commits: {nodes: [{commit: {committedDate: ago(30), statusCheckRollup: {state: "SUCCESS"}}}]},
		reviews: {nodes: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")]}}),
	pr(68; {reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(69; {reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "head69"}}]}}),
	pr(70; {reviews: {nodes: [round(60; 2; "no") + {commit: {oid: "head70"}}]}}),
	pr(71; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 24) + on(71)]},
		timelineItems: {nodes: [asked("me"; 10)]}}),
	pr(72; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 24) + on(72)]},
		timelineItems: {nodes: [asked("me"; 30)]}}),
	pr(73; {isDraft: true, reviewDecision: "APPROVED", reviews: {nodes: [rv("bob"; "APPROVED"; 20)]}}),
	pr(74; {createdAt: ago(10)}),
	pr(75; bob + {roles: ["reviewed"], reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(76; {commits: {nodes: [{commit: {committedDate: ago(30), statusCheckRollup: {state: "SUCCESS"}}}]},
		reviews: {nodes: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")]},
		reviewThreads: {nodes: [thread("me"; who("carol"); 35) + {isResolved: true}]}}),
	pr(77; bob + {roles: ["reviewed"], reviewDecision: "APPROVED",
		reviews: {nodes: [rv("me"; "APPROVED"; 30) + {commit: {oid: "head77"}}, round(24; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(78; {commits: {nodes: [{commit: {committedDate: ago(30), statusCheckRollup: {state: "SUCCESS"}}}]},
		reviews: {nodes: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")]},
		reviewThreads: {nodes: [thread("me"; who("me"); 35) + {isResolved: true}
			| .latest.pageInfo = {hasPreviousPage: true}]}}),
	pr(79; bob + {roles: ["reviewer", "reviewed"], timelineItems: {nodes: [asked("me"; 20)]},
		reviews: {nodes: [rv("me"; "COMMENTED"; 30) + {commit: {oid: "head79"}},
			round(10; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(80; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 60),
		round(24; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(81; {commits: {nodes: [{commit: {committedDate: ago(30), statusCheckRollup: {state: "SUCCESS"}}}]},
		reviews: {nodes: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")]},
		reviewThreads: {pageInfo: {hasNextPage: true}, nodes: []}}),
	pr(82; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 20) + {commit: {oid: "older"}},
		round(10; 2; "no") + {commit: {oid: "older"}}]}}),
	pr(83; bob + {roles: ["reviewed"],
		reviews: {nodes: [round(24; 2; "no") + {state: "CHANGES_REQUESTED", commit: {oid: "older"}}]}}),
	pr(84; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "CHANGES_REQUESTED"; 12) + {commit: {oid: "older"}}]}}),
	pr(85; bob + {roles: ["reviewed"], reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "older"}},
		rv("me"; "CHANGES_REQUESTED"; 12) + {commit: {oid: "older"}}]}}),
	# A review of mine that asked for nothing, on a commit before the head: a comment, an approval of an approved PR, a
	# Ready round. A push by the author asks for a look again all the same. #87 approved after the head commit was made,
	# on the commit before it (made before the review, pushed after it): the commit tells, not the dates.
	pr(86; bob + {roles: ["reviewed"], reviews: {nodes: [rv("me"; "COMMENTED"; 60)]}}),
	pr(87; bob + {roles: ["reviewed"], reviewDecision: "APPROVED", reviews: {nodes: [rv("me"; "APPROVED"; 24)]}}),
	pr(88; bob + {roles: ["reviewed"], reviews: {nodes: [round(60; 0; "yes")]}})]'
status --json
since() { jq -r ".[\"P$1\"] | $2" "$stub/prs.json"; }
expect "next: runs" '[[ $rc == 0 && $(jq ".prs | length" <<<"$out") == 39 ]]'
while IFS='~' read -r n want; do
	expect "next: #$n is $want" '[[ $(next "$n") == "$want" ]]'
done <<'T'
50~now threads: Answer 1 thread
51~hand find-reviewer: Find a reviewer
52~hand find-reviewer: Find a reviewer
53~hand find-reviewer: Find a reviewer
54~now threads: Answer 2 threads
55~wait others: Waiting on others
56~hand ask-again: Ask carol to review again
57~wait review: Waiting on carol
58~hand find-reviewer: Find a reviewer
59~now rethink: Rethink the approach (round 1)
60~hand find-reviewer: Find a reviewer
61~hand mark-ready: Mark ready for review
62~wait checks: Checks running
63~hand find-reviewer: Find a reviewer
64~now review: Review
65~now review-again: Review again
66~wait review: Waiting on dave, core
67~now loop-stop: Look at what keeps coming back, and decide it with the author before the next round
68~now round: Run round 2
69~now fix-findings: Fix 2 findings (round 1)
70~now fix-findings: Fix 2 findings (round 1)
71~now review: Review again
72~wait others: Waiting on others
73~hand mark-ready: Mark ready for review
74~hand find-reviewer: Find a reviewer
75~now review-again: Review again
76~now round: Run round 5
77~wait author-merge: bob to merge
78~now round: Run round 5 (the loop check may stop it: --check says)
79~now review: Review again
80~now review-again: Review again
81~now round: Run round 5 (the loop check may stop it: --check says)
82~now review-again: Review again
83~now review-again: Review again
84~now review-again: Review again
85~now review-again: Review again
86~now review-again: Review again
87~now review-again: Review again
88~now review-again: Review again
T
expect "next since: a review of mine that asked for nothing, then a push: from the push" \
	'[[ $(field 87 ".next.since" | jq -r .) == $(since 87 ".commits.nodes[0].commit.committedDate") ]]'
expect "next since: a round, then a change request of mine, both after the push on an older commit: from the first" \
	'[[ $(field 85 ".next.since" | jq -r .) == $(since 85 ".reviews.nodes[0].submittedAt") ]]'
expect "next since: a change request of mine after the push, on an older commit, from the review" \
	'[[ $(field 84 ".next.since" | jq -r .) == $(since 84 ".reviews.nodes[0].submittedAt") ]]'
expect "next since: a change request my round made after the push, from the round" \
	'[[ $(field 83 ".next.since" | jq -r .) == $(since 83 ".reviews.nodes[0].submittedAt") ]]'
expect "next since: a change request that stood at the push, from the push, though a round on an older head posted later" \
	'[[ $(field 80 ".next.since" | jq -r .) == $(since 80 ".commits.nodes[0].commit.committedDate") ]]'
expect "next since: a reviewer's round that left blockers on an older head, from when it posted" \
	'[[ $(field 75 ".next.since" | jq -r .) == $(since 75 ".reviews.nodes[0].submittedAt") ]]'
expect "next: a reply in a review thread since the last round lifts the stop, as the rounds check counts it" \
	'[[ $(field 76 .loop_check.decision) == "\"warn\"" ]]'
expect "next since: a head the last round did not review, from that round when it posted after the push" \
	'[[ $(field 68 ".next.since" | jq -r .) == $(since 68 ".reviews.nodes[0].submittedAt") ]]'
expect "next: the loop check stops #67's next round, as its own decision says" \
	'[[ $(field 67 .loop_check.decision) == "\"stop\"" ]]'
expect "next since: never before the PR was opened (#74's last commit is older)" \
	'[[ $(field 74 ".next.since" | jq -r .) == $(since 74 ".createdAt") ]]'
expect "next since: a thread's latest comment, the latest request of a reviewer (the longest wait of several)" \
	'[[ $(field 54 ".next.since" | jq -r .) == $(since 54 ".reviewThreads.nodes[1].latest.nodes[0].createdAt") &&
		$(field 57 ".next.since" | jq -r .) == $(since 57 ".timelineItems.nodes[1].createdAt") &&
		$(field 64 ".next.since" | jq -r .) == $(since 64 ".timelineItems.nodes[0].createdAt") &&
		$(field 66 ".next.since" | jq -r .) == $(since 66 ".timelineItems.nodes[2].createdAt") ]]'
expect "next: the turn is unchanged (my own round after my push is still my turn)" \
	'[[ $(turn 63) == "me: round 1 after your last push" ]]'
expect "next: the query asks for the threads' authors and the review requests' times" \
	'[[ $(grep -c "timelineItems(itemTypes: \[REVIEW_REQUESTED_EVENT\]" "$root/lib/status.sh") == 1 &&
		$(grep -c "latest: comments(last: 10)" "$root/lib/status.sh") == 1 ]]'

# ── Superseded and restarts: B supersedes A, an older open PR by the same author in the same repo, when they have the
# same title (trimmed, any case) or B's description says it replaces, supersedes or restarts A (#N or A's URL) ──
setup 'def at($h; $t): {createdAt: ago($h), title: $t};
	def says($b): {body: $b};
	[pr(1; at(100; "Fix the export") + {reviews: {nodes: [round(24; 3; "no")]}}),
	pr(2; at(50; "  fix the EXPORT ") + {additions: 900, reviews: {nodes: [round(24; 1; "no")]}}),
	pr(3; bob + at(40; "Fix the export") + {roles: ["reviewed"]}),
	pr(4; at(40; "Fix the export") + {repository: {nameWithOwner: "o/x"}, url: "https://github.com/o/x/pull/4"}),
	pr(10; at(100; "A10")), pr(11; at(90; "B11") + says("Replaces #10")),
	pr(12; at(100; "A12")), pr(13; at(90; "B13") + says("Done.\n\nThis SUPERSEDES #12.")),
	pr(14; at(100; "A14")), pr(15; at(90; "B15") + says("restart of #14")),
	pr(16; at(100; "A16")), pr(17; at(90; "B17") + says("Restarts https://github.com/o/r/pull/16")),
	pr(18; at(100; "A18")), pr(19; at(90; "B19") + says("Supersedes: HTTP://GitHub.com/O/R/pull/18/files")),
	pr(20; at(100; "A20")), pr(21; at(90; "B21") + says("fixes #20, see #20, replaced #20, replaces #200, "
		+ "replaces o/r#20, closes https://github.com/o/r/pull/20, replaces https://github.com/o/x/pull/20, "
		+ "replaces https://github.com/o/r/issues/20, misreplaces #20")),
	pr(22; at(100; "B22") + says("replaces #23")), pr(23; at(60; "A23")),
	pr(30; at(100; "Retry")), pr(31; at(90; "retry")), pr(32; at(80; "Retry")),
	pr(34; at(100; "A34")), pr(35; at(90; "A35")), pr(36; at(80; "B36") + says("Replaces #34. Supersedes #35.")),
	pr(40; at(50 * 24; "Old") + {updatedAt: ago(40 * 24)}), pr(41; at(90; "old"))]'
links='[.superseded_by, .restart_of] | map(. // "-" | sub("^github\\.com/o/r#"; "#")) | join(" ")'
status --json --all
expect "superseded: runs" '[[ $rc == 0 && $(jq ".prs | length" <<<"$out") == 26 ]]'
while IFS='~' read -r n want; do
	expect "superseded: #$n: superseded by, restart of: $want" '[[ $(field "$n" "$links" | tr -d \") == "$want" ]]'
done <<'T'
1~#2 -
2~- #1
3~- -
10~#11 -
11~- #10
12~#13 -
13~- #12
14~#15 -
15~- #14
16~#17 -
17~- #16
18~#19 -
19~- #18
20~- -
21~- -
22~- -
23~- -
30~#32 -
31~#32 #30
32~- #31
34~#36 -
35~#36 -
36~- #35
40~#41 -
41~- #40
T
expect "superseded: not in another repo" \
	'[[ $(jq -c ".prs[] | select(.key == \"github.com/o/x#4\") | [.superseded_by, .restart_of]" <<<"$out") == "[null,null]" ]]'
expect "superseded: each keeps its own label and rounds" \
	'[[ $(field 1 "[.label, (.rounds | length)]") == "[\"early\",1]" && $(field 2 "[.label, (.rounds | length)]") == "[\"early\",1]" ]]'
expect "--json: every field has the contract's type, with restarts" '[[ $(jq "$contract" <<<"$out") == true ]]'
status --json
expect "superseded: a hidden PR still counts: #41 restarts #40, which is stale" \
	'[[ $(field 41 "$links" | tr -d \") == "- #40" && -z $(field 40 .key) ]]'
rest='(.prs | map(.key == "github.com/o/r#1") | index(true)) as $i | $i > 0
	and (.prs | map(.superseded_by != null) | . == sort)'
expect "superseded: sorted last, though #1 is my turn and Early" \
	'[[ $(turn 1) == "me: round 1 after your last push" && $(field 1 .label) == "\"early\"" &&
		$(jq "$rest" <<<"$out") == true ]]'
status
expect "table: superseded by on the ↳ line" '[[ $(notes 1) == " ↳ superseded by #2" ]]'
expect "table: restart of, after the flags, with the rounds and label of the PR it restarts" \
	'[[ $(notes 2) == " ↳ too-big · restart of #1 (1 round, Early)" ]]'
expect "table: both on one line" \
	'[[ $(notes 31) == " ↳ restart of #30 (0 rounds, New) · superseded by #32" ]]'
expect "table: restart of a hidden PR" '[[ $(notes 41) == " ↳ restart of #40 (hidden)" ]]'

# ── Superseded: the edges of a reference, and of a title and an author that match ──
setup 'def at($h; $t): {createdAt: ago($h), title: $t};
	def says($b): {body: $b};
	[pr(50; at(100; "A50")), pr(51; at(90; "B51") + says("Replaces #50b2aa with the new theme color")),
	pr(52; at(100; "A52")), pr(53; at(90; "B53") + says("replaces https://github.com/o/r/pull/52b")),
	pr(54; at(100; "A54")), pr(55; at(90; "B55") + says("Replaces #54.")),
	pr(56; at(100; "A56")), pr(57; at(90; "B57") + says("Replaces #56, the first try")),
	pr(58; at(100; "A58")), pr(59; at(90; "B59") + says("(replaces #58)")),
	pr(60; at(100; "A60")), pr(61; at(90; "B61") + says("(replaces https://github.com/o/r/pull/60)")),
	pr(62; at(100; "Éditer le profil")), pr(63; at(90; " éditer le PROFIL")),
	pr(64; at(100; "Straße")), pr(65; at(90; "STRASSE")),
	pr(66; at(100; "ö a.b(c)")), pr(67; at(90; "Ö aXb(c)")),
	pr(68; at(100; "É a.b(c)")), pr(69; at(90; "é A.B(C)")),
	pr(70; at(100; "a.b(c)")), pr(71; at(90; "aXb(c)")),
	def by($l): {author: {__typename: "User", login: $l}, roles: ["reviewed"]};
	pr(72; by("Ghost") + at(100; "Gone")), pr(73; by("ghost") + at(90; "gone")),
	pr(74; by("ghost") + at(100; "Left")), pr(75; by("Ghost") + at(90; "left")),
	pr(76; by("Bob") + at(100; "Bob work")), pr(77; by("bob") + at(90; "bob work"))]'
status --json --all
while IFS='~' read -r n want why; do
	expect "superseded: $why: #$n: $want" '[[ $rc == 0 && $(field "$n" "$links" | tr -d \") == "$want" ]]'
done <<'T'
51~- -~#N followed by letters is not a reference (#50b2aa)
50~- -~#N followed by letters is not a reference (#50b2aa)
53~- -~a URL whose number goes on is not a reference (/pull/52b)
52~- -~a URL whose number goes on is not a reference (/pull/52b)
55~- #54~#N then a full stop (control)
57~- #56~#N then a comma (control)
59~- #58~#N then a parenthesis (control)
61~- #60~a URL then a parenthesis (control)
62~#63 -~the same title in any case, accented letters too (Éditer, éditer)
64~#65 -~the same title in any case, as Unicode folds it (Straße, STRASSE)
66~- -~a title is not a regex (ö a.b(c), Ö aXb(c); control: b54cd28 compared in ASCII lowercase)
68~#69 -~the same title in any case, with what a regex treats as special (É a.b(c), é A.B(C))
70~- -~a title is not a regex, ASCII only (control)
72~- -~never ghost, in any case (Ghost, then ghost)
74~- -~never ghost, in any case (ghost, then Ghost; control)
76~#77 -~the same author in any case (Bob, then bob; control)
T

# ── Superseded: what the matcher costs, 200 PRs in 10 repos, 20 by one author in each, none related: it compares only
# the PRs of one author in one repo. The bound is loose (well under a second takes it); a scan of every pair took 3 ──
cost='[range(200) as $i | {hide: null, body: "Part \($i) of the widget.\n\nFixes #\(9000 + $i), see #\($i + 1).",
	pr: {key: "github.com/o/r\($i % 10)#\($i + 1)", url: "https://github.com/o/r\($i % 10)/pull/\($i + 1)",
		title: "Change part \($i) of the widget", author: "me", roles: ["author"], label: "new", flags: [],
		turn: {who: "others"}, created_at: (1700000000 + $i * 60 | todate), updated_at: "2026-01-01T00:00:00Z",
		restart_of: null, superseded_by: null}}]
	| [{account: {}, prs: .}] | now as $t | status_merge(null; {all: false, ignore: [], role: null}) as $s
	| [($s.prs | length), ($s.prs | map(select(.superseded_by != null or .restart_of != null)) | length), now - $t]'
out=$(jq -n -c -L "$root/lib" "include \"status\"; $cost")
expect "superseded: 200 PRs, 20 per author and repo, none related, in under a second" \
	'[[ $(jq -c ".[:2]" <<<"$out") == "[200,0]" && $(jq ".[2] < 1" <<<"$out") == true ]]'

# ── --md: the table's rows, order and last line, in Markdown ──
setup '[pr(1; {createdAt: ago(100), updatedAt: ago(5), title: "Use `a|b` in <x> \\ y",
		reviews: {nodes: [round(24; 3; "no")]}}),
	pr(2; {createdAt: ago(50), title: "use `a|b` in <x> \\ y"}), pr(3; {author: {__typename: "Bot", login: "ci"}})]'
status --md
want=$(
	cat <<'M'
| NEXT | PR | LABEL | ROUNDS | BLOCKING | APPROACH | SIZE | AGE | TITLE |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| hand | [o/r#2](https://github.com/o/r/pull/2) | New | 0 | – | – | 12 3f | 2d | use \`a\|b\` in \<x\> \\ y<br>↳ Find a reviewer · restart of #1 (1 round, Early) |
| now | [o/r#1](https://github.com/o/r/pull/1) | Early | 1 | 3 | sound | 12 3f | 4d | Use \`a\|b\` in \<x\> \\ y<br>↳ Run round 2 · superseded by #2 |

1 hidden: 1 bots  (--all shows them)
M
)
expect "--md: the exact table, escaped titles, linked keys, ↳ in the title cell, the hidden line" \
	'[[ $rc == 0 && "$out" == "$want" && ! -s "$stub/err" ]]'
status --md --all
expect "--md --all: no hidden line" '[[ $rc == 0 && $(grep -c "^| " <<<"$out") == 5 && $(tail -1 <<<"$out") == "| "* ]]'
status --md --json
expect "--md and --json: not both" \
	'[[ $rc == 1 && -z $out && $(cat "$stub/err") == "Error: --json and --md can"*" be used together" ]]'

# A title's text shows as it is: each character Markdown reads inline is escaped (a backslash, which a renderer drops
# before any ASCII punctuation), a # at its start too.
setup '[pr(1; {title: "Support *literal* globs"}), pr(2; {title: "[x](y)"}), pr(3; {title: "![i](u)"}),
	pr(4; {title: "~~s~~"}), pr(5; {title: "a_b_c"}), pr(6; {title: "#1 first & <b> > c"}),
	pr(7; {title: "x # y: done"}), pr(8; {title: "**b** `c` <https://e.x> &amp; \\ | !"})]'
status --md
cell() { grep "/pull/$1)" <<<"$out" | sed -E 's/^\|( [^|]* \|){8} //; s/ \|$//; s/<br>↳ .*//'; }
while IFS='~' read -r n want; do
	expect "--md: the title's text, escaped: #$n: $want" '[[ $(cell "$n") == "${want% (control*}" ]]'
done <<'T'
1~Support \*literal\* globs
2~\[x\](y)
3~\!\[i\](u)
4~\~\~s\~\~
5~a\_b\_c
6~\#1 first \& \<b\> \> c
7~x # y: done (control: a # inside)
T
status --json
titles=$(jq -c '[.prs[] | {n: (.key | sub(".*#"; "")), title}]' <<<"$out")
status --md
rendered=$(for n in 1 2 3 4 5 6 7 8; do cell "$n"; done | jq -R -s -c --argjson t "$titles" '
	def unescape: gsub("\\\\(?<c>[!-/:-@\\[-`{-~])"; .c);
	split("\n")[:-1] | to_entries
	| map(.value as $c | "\(.key + 1)" as $n | ($t[] | select(.n == $n) | .title) as $title
		| select(($c | unescape) != $title or ($c | gsub("\\\\[!-/:-@\\[-`{-~]"; "") | test("[\\\\`*_\\[\\]<>!|~&]"))
			or ($c | startswith("#"))) | $title)')
expect "--md: each title, rendered, is its text: once unescaped, no inline Markdown character is left" \
	'[[ $rc == 0 && $rendered == "[]" ]]'
setup '[pr(3; {author: {__typename: "Bot", login: "ci"}})]'
status --md
expect "--md: no PRs, as the table says it" '[[ $rc == 0 && "$out" == "No open PRs to show."$'"'"'\n\n'"'"'"1 hidden: 1 bots  (--all shows them)" ]]'

# ── Comments past the last 100: read back to the push or the last round, only for a PR whose answer needs them ──
setup '
	def say($login; $h): {createdAt: ago($h), body: "hm", author: {__typename: "User", login: $login}};
	def bots($n; $h): [range($n) | {createdAt: ago($h), body: "ci", author: {__typename: "Bot", login: "ci"}}];
	def churning: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")];
	[pr(80; {comments: {nodes: ([say("carol"; 30)] + [range(100) | say("me"; 10)])}}),
	pr(81; bob + {roles: ["reviewed"], reviews: {nodes: churning},
		comments: {nodes: ([say("carol"; 20)] + bots(100; 10))}}),
	pr(82; bob + {roles: ["reviewed"], comments: {nodes: bots(101; 10)}}),
	pr(83; {comments: {nodes: ([say("dave"; 60), say("carol"; 30)] + [range(99) | say("me"; 10)])}}),
	pr(84; {comments: {nodes: [range(101) | say("me"; 60)]}}),
	pr(85; bob + {roles: ["reviewed"], reviews: {nodes: churning}, comments: {nodes: bots(101; 10)}})]'
status --json
expect "comments: a comment before the last 100 is my turn" \
	'[[ $rc == 0 && $(turn 80) == "me: carol commented after your last push" ]]'
expect "comments: a comment before the last 100 lifts the stop" \
	'[[ $(field 81 "[.label, .loop_check.decision]") == "[\"churning\",\"warn\"]" ]]'
expect "comments: nothing before the last 100 that lifts it, still a stop" \
	'[[ $(field 85 .loop_check.decision) == "\"stop\"" ]]'
expect "comments: one more page for #80, #81 and #85 each, none for the others" \
	'[[ $(cut -d" " -f1 "$stub/pages.log" | sort | paste -sd, -) == "P80,P81,P85" ]]'
expect "comments (control): no more page, the same answer: no stop, an answer in the page, all before the push" \
	'[[ $(turn 82) == "others: waiting on others" && $(turn 83) == "me: carol commented after your last push" &&
		$(turn 84) == "others: waiting on others" ]]'
touch "$stub/fail.pages"
status --json
expect "comments: a page that fails is the account's error, the PR still listed with what was read" \
	'[[ $rc == 1 &&
		$(jq -r ".accounts[0].error" <<<"$out") == "could not read the older comments of o/r#80: HTTP 502"* &&
		$(turn 80) == "others: waiting on others" && $(jq ".prs | length" <<<"$out") == 6 ]]'

# ── Hidden: bots and stale ──
setup '[pr(30; {author: {__typename: "Bot", login: "dependabot"}}), pr(31; {updatedAt: ago(40 * 24)}), pr(32; {})]'
status --json
expect "hidden: bots and stale PRs are counted, not listed" \
	'[[ $(jq -c "[[.prs[].key], .hidden]" <<<"$out") == "[[\"github.com/o/r#32\"],{\"bots\":1,\"stale\":1,\"ignored\":0}]" ]]'
status --json --all
expect "--all: lists them, the stale one labelled stale" \
	'[[ $(jq ".prs | length" <<<"$out") == 3 && $(field 31 "[.label, .turn.reason]") == "[\"stale\",\"no activity for 40 days\"]" &&
		$(field 30 .author) == "\"dependabot[bot]\"" && $(jq -c .hidden <<<"$out") == "{\"bots\":0,\"stale\":0,\"ignored\":0}" ]]'
status --json --stale-days 50
expect "--stale-days: a PR updated 40 days ago is not stale at 50" '[[ $(jq -c .hidden.stale <<<"$out") == 0 && -n $(field 31 .key) ]]'
status
expect "table: the hidden PRs on the last line" '[[ $(tail -1 <<<"$out") == "2 hidden: 1 bots · 1 stale  (--all shows them)" ]]'
status --stale-days x
expect "--stale-days: a number" '[[ $rc == 1 ]]'

# ── The review worktree: from pr.json, read only ──
mkdir -p "$stub/state/github.com/o/r/32" "$stub/state/github.com/o/r/31"
echo '{"worktree": "/repos/o/r.reviews/pr-32/32", "clone": "/repos/o/r"}' >"$stub/state/github.com/o/r/32/pr.json"
before=$(tree)
status --json --all
want="[[\"30\",null],[\"31\",null],[\"32\",\"/repos/o/r.reviews/pr-32/32\"]]"
expect "worktree: from the PR's pr.json, else null" \
	'[[ $(jq -c "[.prs[] | [(.key | sub(\".*#\"; \"\")), .worktree]] | sort" <<<"$out") == "$want" ]]'
expect "read-only: the state folder is unchanged, but for status's cache" '[[ $(tree) == "$before" ]]'

# ── Rounds: the same records as rounds --json, from the same reviews ──
nl=$'\n'
backfill_body="<!-- gh-pr-review generated -->${nl}### Approach${nl}**Approach:** Questionable${nl}${nl}### Issues${nl}"
backfill_body+="#### 🚨 Critical (Must Fix Before Merge)${nl}- **\`a.js:1\` — crit.**${nl}"
backfill_body+="#### ⚠️ Important (Should Fix)${nl}- **\`b.js:2\` — imp one.**${nl}"
backfill_body+="#### 💡 Minor (Nice to Have)${nl}*(none found)*${nl}### Assessment${nl}**Ready to merge?** No"
marker='{"schema":1,"source":"model","round":7,"head_sha":"stale00","approach":"sound","ready":"yes-with-fixes",'
marker+='"code_review":true,"findings":[],"counts":{"open_blocking":1,"critical":0,"important":1,"minor":1}}'
jq -n --arg b "$backfill_body" --arg m "<!-- gh-pr-review generated -->${nl}<!-- gh-pr-review:round ${marker} -->${nl}x" \
	--arg r "<!-- gh-pr-review generated -->${nl}### Approach${nl}**Approach:** Rethink" '
	def rest($id; $body; $at; $login; $assoc): {id: $id, body: $body, state: "COMMENTED", commit_id: "c\($id)",
		submitted_at: $at, author_association: $assoc, user: {login: $login, type: "User"}};
	[rest(1; "plain"; "2026-01-01T08:00:00Z"; "carol"; "MEMBER"), rest(2; $b; "2026-01-02T10:00:00Z"; "me"; "CONTRIBUTOR"),
	 rest(3; $m; "2026-01-03T10:00:00Z"; "ann"; "COLLABORATOR"), rest(4; $m; "2026-01-03T11:00:00Z"; "x"; "CONTRIBUTOR"),
	 rest(5; $r; "2026-01-04T10:00:00Z"; "ann"; "OWNER"), rest(6; $b; "2026-01-05T10:00:00Z"; "me"; "NONE")
		+ {state: "PENDING", submitted_at: null}, rest(7; $m; "2026-01-06T10:00:00Z"; "me"; "MEMBER")]
	| {"50": ., "51": .}' >"$stub/rest.json"
# The same reviews as GraphQL gives them; #51 has more than 100, so status reads them from REST.
jq -n -L "$stub" --slurpfile rest "$stub/rest.json" 'include "t"; [pr(50; bob + {roles: ["reviewed"],
	reviews: {nodes: [$rest[0]["50"][] | {fullDatabaseId: (.id | tostring), body, state, submittedAt: .submitted_at,
	authorAssociation: .author_association, commit: {oid: .commit_id}, author: {__typename: "User", login: .user.login}}]}}),
	pr(51; bob + {roles: ["reviewed"], reviews: {totalCount: 101, nodes: []}})]' >"$stub/all.json"
jq 'map({key: .id, value: del(.roles)}) | from_entries' "$stub/all.json" >"$stub/prs.json"
echo '{"reviewed": ["P50", "P51"]}' >"$stub/search.json"
status --json
status_out=$out
expect "agreement: status reads #51's reviews from REST (more than 100)" \
	'[[ $rc == 0 && $(grep -c "pulls/51/reviews" "$stub/calls.log") == 1 && $(grep -c "pulls/50/reviews" "$stub/calls.log") == 0 ]]'
for n in 50 51; do
	out=$(PATH="$stub:$PATH" GH_PR_REVIEW_USER='' bash "$root/gh-pr-review" rounds "https://github.com/o/r/pull/$n" --json \
		2>"$stub/err") && rc=0 || rc=$?
	rounds_out=$out
	out=$status_out
	expect "agreement #$n: rounds --json runs, with 4 rounds" '[[ $rc == 0 && $(jq ".records | length" <<<"$rounds_out") == 4 ]]'
	expect "agreement #$n: the same rounds, counts and sources" \
		'[[ $(jq -c -L "$root/lib" "include \"status\"; .records | map(status_round)" <<<"$rounds_out") == "$(field "$n" .rounds)" ]]'
	expect "agreement #$n: the same blocking counts" \
		'[[ $(jq -c "[.records[].counts.open_blocking]" <<<"$rounds_out") == "$(field "$n" "[.rounds[].blocking]")" ]]'
	expect "agreement #$n: the loop check is the rounds decision" \
		'[[ $(jq -c .decision <<<"$rounds_out") == "$(field "$n" .loop_check)" ]]'
done
expect "agreement: a backfill, a marker, a Rethink, a marker; the contributor's and the pending one left out" \
	'[[ $(field 50 "[.rounds[] | [.source, .blocking]]") == "[[\"backfill\",2],[\"model\",1],[\"backfill\",null],[\"model\",1]]" ]]'

# ── A failing gh call ──
setup '[pr(60; {}), pr(61; bob + {roles: ["reviewer"]})]'
touch "$stub/fail.reviewer"
status --json
expect "failure: exit 1, the account not ok, with the error" \
	'[[ $rc == 1 && $(jq -c ".accounts[0] | [.ok, (.error | test(\"review-requested:me\"))]" <<<"$out") == "[false,true]" ]]'
expect "failure: the PRs it could read are still listed" '[[ $(jq -c "[.prs[].key]" <<<"$out") == "[\"github.com/o/r#60\"]" ]]'
touch "$stub/fail.reviewer"
status
expect "failure: the table is printed too" '[[ $rc == 1 && $(grep -c "o/r#60 " <<<"$out") == 1 ]]'
# A batch with data and errors: the PR it could read survives, the account carries gh's error, exit 1.
setup '[pr(62; {}), {id: "P63", forbidden: true, roles: ["reviewer"]}]'
status --json
expect "partial batch: the readable PR, the account not ok with the GraphQL error, exit 1" \
	'[[ $rc == 1 && $(jq -c "[.prs[].key]" <<<"$out") == "[\"github.com/o/r#62\"]" &&
		$(jq -c ".accounts[0] | [.ok, (.error | test(\"Resource not accessible by personal access token\"))]" \
			<<<"$out") == "[false,true]" ]]'
# A PR gone since the search is an error too: no exception for NOT_FOUND.
setup '[pr(64; {})]'
echo '{"author": ["P64", "P65"]}' >"$stub/search.json"
status --json
expect "partial batch: a node not found is an error too" \
	'[[ $rc == 1 && $(jq -c "[.prs[].key]" <<<"$out") == "[\"github.com/o/r#64\"]" &&
		$(jq -r ".accounts[0].error" <<<"$out") == *"Could not resolve to a node with the global id of"*P65* ]]'
# A search with data and errors: what it found counts, the account carries the error.
setup '[pr(66; {}), pr(67; bob + {roles: ["reviewer"]})]'
echo "Something went wrong while executing your query." >"$stub/errors.reviewer"
status --json
expect "partial search: what it found, the account not ok with the GraphQL error, exit 1" \
	'[[ $rc == 1 && $(jq -c "[.prs[].key] | sort" <<<"$out") == "[\"github.com/o/r#66\",\"github.com/o/r#67\"]" &&
		$(jq -r ".accounts[0].error" <<<"$out") == *"review-requested:me"*"Something went wrong while executing"* ]]'
# A PR merged or closed since the search is left out, at no extra call.
setup '[pr(68; {state: "MERGED"}), pr(69; {state: "CLOSED"}), pr(70; {})]'
status --json
expect "state: a PR merged or closed since the search is left out, no error, no extra call" \
	'[[ $rc == 0 && $(jq -c "[.prs[].key]" <<<"$out") == "[\"github.com/o/r#70\"]" &&
		$(grep -c "graphql.*--input" "$stub/calls.log") == 1 ]]'
# More than a search can read (1,000): the account is incomplete, with the role and the count, and keeps what it read.
setup '[pr(71; {}), pr(72; bob + {roles: ["reviewer"]})]'
echo 1500 >"$stub/count.author"
status --json
expect "search cap: over 1,000 matches is the account's error, with the role and the count; what was read is kept" \
	'[[ $rc == 1 && $(jq -r ".accounts[0].error" <<<"$out") == *author:me*1500* &&
		$(jq -c "[.prs[].key] | sort" <<<"$out") == "[\"github.com/o/r#71\",\"github.com/o/r#72\"]" ]]'
echo 1000 >"$stub/count.author"
status --json
expect "search cap (control): 1,000 matches can all be read" '[[ $rc == 0 && $(jq ".accounts[0].ok" <<<"$out") == true ]]'
touch "$stub/auth.fail" "$stub/user.fail"
status --json
expect "failure: no account from gh auth status, then no active login: no search" \
	'[[ $rc == 1 && $(jq -c "[.accounts[0].ok, .accounts[0].user, .prs]" <<<"$out") == "[false,null,[]]" &&
		$(grep -c graphql "$stub/calls.log") == 0 ]]'

# ── -u and the host ──
setup '[pr(70; {login: "alt", author: {__typename: "User", login: "alt"},
	repository: {nameWithOwner: "Acme/Widgets"}})]'
host=GHE.example.com:443 status --json -u alt
expect "-u: its token, its login, the GH_HOST host, without its default port and lowercase for gh" \
	'[[ $rc == 0 &&
		$(jq -c ".accounts" <<<"$out") == "[{\"host\":\"GHE.example.com:443\",\"user\":\"alt\",\"ok\":true,\"error\":null}]" &&
		$(grep -c "auth token --hostname ghe.example.com --user alt" "$stub/calls.log") == 1 &&
		$(grep -c "graphql --hostname ghe.example.com .*token=tok-alt" "$stub/calls.log") == 4 &&
		$(grep -c " user --jq" "$stub/calls.log") == 0 && $(grep -c "author:alt" "$stub/calls.log") == 1 ]]'
expect "-u: the account is the author" \
	'[[ $(jq -c ".prs[0] | [.account, .roles]" <<<"$out") == "[\"alt\",[\"author\"]]" ]]'
expect "key: show's, host_key of the host and GitHub's owner/repo" \
	'[[ $(jq -r ".prs[0].key" <<<"$out") == "ghe.example.com/Acme/Widgets#70" ]]'
GH_TOKEN=canary-not-a-dummy GITHUB_TOKEN=canary-not-a-dummy status --json
expect "credentials: a token that is not the stub's dummy is never written down" \
	'[[ $rc == 0 && $(grep -c "token=other" "$stub/calls.log") -ge 1 ]] && ! grep -rq canary-not-a-dummy "$stub"'
touch "$stub/token.fail"
status --json -u nobody
expect "-u: an account without a login fails, still prints" \
	'[[ $rc == 1 && $(jq -c "[.accounts[0].user, .accounts[0].ok, .prs]" <<<"$out") == "[\"nobody\",false,[]]" ]]'

# ── Accounts: every login gh auth status knows, on every host; or the config's list ──
auth='{"hosts": {"ghe.example.com": [{"host": "ghe.example.com", "login": "gm", "state": "success"}],
	"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "alt"}]}}'
accounts='[.accounts[] | "\(.host)/\(.user)/\(.ok)"] | join(",")'
keys='[.prs[] | "\(.key | sub("/o/r#"; "#")) \(.account) \(.roles | join("+"))"] | sort | join(",")'
setup '[pr(1; {}), pr(2; {}), pr(3; bob + {roles: ["reviewed"]}), pr(2; bob + {login: "alt", roles: ["reviewer"]}),
	pr(4; {login: "alt"}), pr(5; {login: "gm"})]'
echo "$auth" >"$stub/auth.json"
status --json
expect "accounts: each one gh auth status lists, in its order, each ok" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "ghe.example.com/gm/true,github.com/me/true,github.com/alt/true" ]]'
expect "accounts: each with its own token on its own host" \
	'[[ $(grep -c "graphql --hostname ghe.example.com .*token=tok-gm" "$stub/calls.log") == 4 &&
		$(grep -c "graphql --hostname github.com .*token=tok-me" "$stub/calls.log") == 4 &&
		$(grep -c "graphql --hostname github.com .*token=tok-alt" "$stub/calls.log") == 4 &&
		$(grep -c "auth token --hostname ghe.example.com --user gm" "$stub/calls.log") == 1 ]]'
want="github.com#2 alt author+reviewer,github.com#3 me reviewed,github.com#4 alt author"
expect "accounts: a PR seen by two accounts is one row, roles merged, under the account whose turn it is" \
	'[[ $(jq -r "$keys" <<<"$out") == "ghe.example.com#5 gm author,github.com#1 me author,$want" ]]'
status
want="ghe.example.com/o/r#5,o/r#1,o/r#2,o/r#3,o/r#4"
expect "table: a PR's host before owner/repo#N, but github.com's" \
	'[[ $(awk "NR > 1 && NF > 0 && \$1 != \"↳\" {print \$2}" <<<"$out" | sort | paste -sd, -) == "$want" ]]'
touch "$stub/notoken.alt"
status --json
expect "accounts: one that fails is listed with its error, the others still are, exit 1" \
	'[[ $rc == 1 && $(jq -r "$accounts" <<<"$out") == "ghe.example.com/gm/true,github.com/me/true,github.com/alt/false" &&
		$(jq -r ".accounts[2].error" <<<"$out") == "no stored gh login for '"'"'alt'"'"' on github.com"* &&
		$(jq -r "$keys" <<<"$out") == "ghe.example.com#5 gm author,github.com#1 me author,github.com#2 me author,github.com#3 me reviewed" ]]'
rm "$stub/notoken.alt"
config '{"accounts": [{"user": "alt"}, {"host": "GHE.example.com:443", "user": "gm"}]}'
status --json
expect "accounts: the config's list, host default github.com; gh auth status is not asked" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "github.com/alt/true,GHE.example.com:443/gm/true" &&
		$(grep -c "auth status" "$stub/calls.log") == 0 && $(grep -c "token=tok-me" "$stub/calls.log") == 0 &&
		$(grep -c "graphql --hostname ghe.example.com .*token=tok-gm" "$stub/calls.log") == 4 ]]'
expect "accounts: the config's order decides the account of a PR" \
	'[[ $(jq -r "[.prs[] | select(.key == \"github.com/o/r#2\") | .account, (.roles | join(\"+\"))] | join(\" \")" \
		<<<"$out") == "alt reviewer" ]]'
config '{"accounts": "me"}'
status --json
expect "accounts: a config list that is not one is an error" '[[ $rc == 1 && $(cat "$stub/err") == *accounts* ]]'
rm "$stub/config/gh-pr-review/config.json"
status --json -u alt
expect "-u: keeps that account only, gh auth status not asked" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "github.com/alt/true" && $(grep -c "auth status" "$stub/calls.log") == 0 &&
		$(jq -r "$keys" <<<"$out") == "github.com#2 alt reviewer,github.com#4 alt author" ]]'

# ── Accounts at the same time: the accounts, and the searches of each, run at once; the result, the errors and their
# order are those of one account and one search after the other ──
setup '[pr(1; {}), pr(3; bob + {roles: ["reviewed"]}), pr(4; {login: "alt"}), pr(5; {login: "gm"})]'
echo "$auth" >"$stub/auth.json"
echo 2 >"$stub/search.sleep"
start=$(date +%s)
status --json
took=$(($(date +%s) - start))
expect "at once: 9 searches of 2 s each take less than half their sum, 18 s" '[[ $rc == 0 && $((took * 2)) -lt 18 ]]'
expect "at once: every search starts before the first one ends" \
	'[[ $(grep -c "^start " "$stub/searches.log") == 9 && $(sed -n "/^end /q;p" "$stub/searches.log" | wc -l) -eq 9 ]]'
expect "at once: each search with the token of the login it searches for, gh auth status once" \
	'[[ $(grep -c -- --paginate "$stub/calls.log") == 9 &&
		$(grep -c -- "--paginate .*:\(gm *token=tok-gm\|me *token=tok-me\|alt *token=tok-alt\)$" \
			"$stub/calls.log") == 9 &&
		$(grep -c "^auth status " "$stub/calls.log") == 1 ]]'
json=$(jq -c 'del(.generated_at)' <<<"$out")
cache=$(jq -c 'del(.generated_at, .accounts[].prs[].fetched_at)' "$stub/state/status-cache.json")
rm "$stub/search.sleep"
echo 1 >"$stub/search.sleep.gm"
status --json
expect "at once: the first account ending last changes nothing: the same JSON and cache" \
	'[[ $rc == 0 && $(grep "^end " "$stub/searches.log" | tail -3 | grep -c "^end gm ") == 3 &&
		$(jq -c "del(.generated_at)" <<<"$out") == "$json" &&
		$(jq -c "del(.generated_at, .accounts[].prs[].fetched_at)" "$stub/state/status-cache.json") == "$cache" ]]'
touch "$stub/fail.author.gm" "$stub/fail.reviewed.gm" "$stub/fail.reviewer.alt"
status --json
expect "at once: a failing search is its account's error only, what the others found is listed, exit 1" \
	'[[ $rc == 1 &&
		$(jq -r "$accounts" <<<"$out") == "ghe.example.com/gm/false,github.com/me/true,github.com/alt/false" &&
		$(jq -r ".accounts[0].error" <<<"$out") == *"(author:gm)"* &&
		$(jq -r "$keys" <<<"$out") == "github.com#1 me author,github.com#3 me reviewed,github.com#4 alt author" ]]'
want="Error: could not search the PRs of gm on ghe.example.com (author:gm): HTTP 502
Error: could not search the PRs of gm on ghe.example.com (reviewed-by:gm): HTTP 502
Error: could not search the PRs of alt on github.com (user-review-requested:alt): HTTP 502"
expect "at once: stderr in the accounts' and the roles' order, whole lines, the account that ends last first" \
	'[[ $(cat "$stub/err") == "$want" ]]'
mkdir "$stub/tmp"
TMPDIR=$stub/tmp status --json
expect "at once: no temporary file left" '[[ $rc == 1 && -z $(ls -A "$stub/tmp") ]]'
# Interrupted while it reads: ^C (SIGINT to the run's process group, which the account workers, background jobs, don't
# get) or SIGTERM (the dashboard's stop, to the group), while its 9 searches or its queries for PRs' data run. It stops
# every worker and gh call, waits for them, then leaves no temporary file, and exits as the signal says: once it
# returns, no stub gh nor its sleep is still running, and none ends later.
rm -r "$stub"/fail.* "$stub/search.sleep.gm" "$stub/tmp"
mkdir "$stub/tmp"
interrupt() { # <signal> <stub file that sleeps> <starts to wait for>: SIGINT|SIGTERM to the run once they started
	local _
	rm -f "$stub/pids.log"
	: >"$stub/searches.log"
	echo 10 >"$stub/$2"
	set -m
	PATH="$stub:$PATH" GH_PR_REVIEW_USER='' GH_PR_REVIEW_STATE="$stub/state" XDG_CONFIG_HOME="$stub/config" \
		TMPDIR=$stub/tmp bash "$root/gh-pr-review" status --refresh >/dev/null 2>&1 &
	pid=$!
	set +m
	for _ in $(seq 1 100); do
		[[ $(grep -c "^start " "$stub/searches.log") -lt $3 ]] || break
		sleep 0.1
	done
	started=$(grep -c "^start " "$stub/searches.log") || true
	kill "-$1" -- "-$pid"
	rc=0
	wait "$pid" || rc=$?
	alive=0
	while read -r p; do
		! kill -0 "$p" 2>/dev/null || alive=$((alive + 1))
	done <"$stub/pids.log"
	sleep 1
	ends=$(grep -c "^end " "$stub/searches.log") || true
	# What the run left running (none) is stopped here: no process outlives the test.
	while read -r p; do
		kill "$p" 2>/dev/null || true
	done <"$stub/pids.log"
	rm "$stub/$2"
}
interrupt INT search.sleep 9
expect "at once: ^C while its 9 searches run: it stops, exit 130, no temporary file" \
	'[[ $started == 9 && $rc == 130 && -z $(ls -A "$stub/tmp") ]]'
expect "at once: ^C while its 9 searches run: no stub gh or sleep left, and none ends later" \
	'[[ $(wc -l <"$stub/pids.log") -eq 18 && $alive == 0 && $ends == 0 ]]'
interrupt TERM search.sleep 9
expect "at once: SIGTERM while its 9 searches run: exit 143, nothing left running, no temporary file" \
	'[[ $started == 9 && $rc == 143 && $alive == 0 && $ends == 0 && -z $(ls -A "$stub/tmp") ]]'
interrupt INT nodes.sleep 12
expect "at once: ^C while each account reads its PRs' data: exit 130, nothing left running, no temporary file" \
	'[[ $started == 12 && $(grep -c " nodes$" "$stub/searches.log") == 3 && $rc == 130 &&
		$(wc -l <"$stub/pids.log") -eq 6 && $alive == 0 && $ends == 9 && -z $(ls -A "$stub/tmp") ]]'

# One copy of the cache in a run: the run's snapshot, which each account reads, keeping its own entries only. While the
# 9 searches of a warm run sleep, the temporary folder holds one file with the cache's content.
status --json
echo 3 >"$stub/search.sleep"
: >"$stub/searches.log"
TMPDIR=$stub/tmp warm=1 status --json &
pid=$!
for _ in $(seq 1 100); do
	[[ $(grep -c "^start " "$stub/searches.log") -lt 9 ]] || break
	sleep 0.1
done
copies=0
while IFS= read -r f; do
	! cmp -s "$f" "$stub/state/status-cache.json" || copies=$((copies + 1))
done < <(find "$stub/tmp" -type f)
wait "$pid"
rm "$stub/search.sleep"
expect "at once: one copy of the cache in the temporary folder, not one per account" \
	'[[ $(grep -c "^start " "$stub/searches.log") == 9 && $copies == 1 && -z $(ls -A "$stub/tmp") ]]'

# ── A PR two accounts read: the row of the account whose turn is most mine (me, merge, author, others), else the first
# account's; --mine and --reviewing keep an account's row only when its own roles match ──
setup 'def p6: {reviewRequests: {nodes: [{requestedReviewer: {login: "alt"}}]}};
	[pr(6; p6), pr(6; p6 + {login: "alt", roles: ["reviewer"]}),
	pr(7; bob + {roles: ["reviewed"]}), pr(7; bob + {login: "alt", roles: ["reviewed"]})]'
jq '.hosts |= {"github.com": .["github.com"]}' <<<"$auth" >"$stub/auth.json"
row='[.prs[] | select(.key == $k) | "\(.account) \(.roles | join("+")) \(.turn.who)"] | join(",")'
pick() { jq -r --arg k "github.com/o/r#$1" "$row" <<<"$out"; }
status --json
expect "shared PR: my PR, alt's review requested: alt's row (its turn is me), with the roles of both" \
	'[[ $rc == 0 && $(pick 6) == "alt author+reviewer me" ]]'
expect "shared PR (control): the same turn for both, the first account's row" '[[ $(pick 7) == "me reviewed others" ]]'
status --json --reviewing
expect "shared PR: --reviewing shows alt's row, the reviewer's, and its roles only" \
	'[[ $rc == 0 && $(pick 6) == "alt reviewer me" && $(pick 7) == "me reviewed others" ]]'
status --json --mine
expect "shared PR: --mine shows my row, the author's" '[[ $rc == 0 && $(pick 6) == "me author others" && -z $(pick 7) ]]'

# ── Superseded with --mine and --reviewing: told among all the PRs read, those the filter leaves out too. I authored
# #8 and #9 (the same title), and alt was asked to review #8 only; #11 restarts #10, and alt was asked to review #11 ──
setup 'def alt: {reviewRequests: {nodes: [{requestedReviewer: {login: "alt"}}]}};
	def at($h; $t): {createdAt: ago($h), title: $t};
	[pr(8; alt + at(100; "Same work")), pr(8; alt + at(100; "Same work") + {login: "alt", roles: ["reviewer"]}),
	pr(9; at(50; "same work")), pr(10; at(100; "A10")), pr(11; alt + at(50; "B11") + {body: "Replaces #10"}),
	pr(11; alt + at(50; "B11") + {body: "Replaces #10", login: "alt", roles: ["reviewer"]})]'
jq '.hosts |= {"github.com": .["github.com"]}' <<<"$auth" >"$stub/auth.json"
row='[.prs[] | select(.key == $k) | "\(.account) \(.turn.who) \(.superseded_by // "-" | sub(".*#"; "#"))"
	+ " \(.restart_of // "-" | sub(".*#"; "#"))"] | join(",")'
status --json
expect "superseded, all roles (control): #8 under alt, superseded by #9; #11 restarts #10" \
	'[[ $rc == 0 && $(pick 8) == "alt me #9 -" && $(pick 9) == "me others - #8" && $(pick 11) == "alt me - #10" ]]'
status --json --mine
expect "superseded, --mine (control): #8 under me, still superseded by #9" \
	'[[ $rc == 0 && $(pick 8) == "me others #9 -" && $(pick 9) == "me others - #8" ]]'
status --json --reviewing
expect "superseded, --reviewing: #8 under alt, superseded by #9, which it leaves out" \
	'[[ $rc == 0 && $(pick 8) == "alt me #9 -" && -z $(pick 9) ]]'
expect "superseded, --reviewing: #11 restarts #10, which it leaves out" \
	'[[ $(pick 11) == "alt me - #10" && -z $(pick 10) ]]'
status --reviewing
expect "superseded, --reviewing: the table's ↳ lines" \
	'[[ $(notes 8) == " ↳ superseded by #9" &&
		$(notes 11) == " ↳ restart of #10 (hidden)" ]]'

# ── On hold and lanes: the config's hold and lanes; a held PR is never stale, a PR is in its first lane ──
setup 'def quiet: {updatedAt: ago(40 * 24)};
	[pr(1; quiet), pr(2; quiet), pr(3; {}), pr(4; {}), pr(5; quiet + {reviews: {nodes: [round(24; 2; "no") + {commit: {oid: "head5"}}]}})]'
config '{"hold": [{"pr": "github.com/O/R#1", "note": "after the migration", "since": "2026-12-01"},
		{"pr": "github.com/o/r#3", "since": "2026-12-03"}],
	"lanes": [{"name": "Storage", "prs": ["github.com/o/r#3", "github.com/o/r#5"],
			"hold": {"note": "Q1", "since": "2026-12-02"}},
		{"name": "Proxy", "prs": ["github.com/o/r#4", "GITHUB.COM/o/r#3"]}, {"name": "Empty", "prs": []}]}'
status --json
expect "hold: runs, a warning for a PR two lanes list" \
	'[[ $rc == 0 && $(cat "$stub/err") == "Warning: github.com/o/r#3 is in more than one of the config'"'"'s lanes: it is in the first" ]]'
expect "hold: a held PR is never stale; one not held still is" \
	'[[ $(field 1 .label) != "\"stale\"" && -z $(field 2 .key) && $(jq .hidden.stale <<<"$out") == 1 ]]'
expect "hold: its own hold, its key in any case" \
	'[[ $(field 1 .hold) == "{\"note\":\"after the migration\",\"since\":\"2026-12-01\",\"lane\":null}" && $(field 1 .lane) == null ]]'
expect "hold: a PR of a held lane is held with its lane, and never stale either" \
	'[[ $(field 5 .hold) == "{\"note\":\"Q1\",\"since\":\"2026-12-02\",\"lane\":\"Storage\"}" &&
		$(field 5 .lane) == "\"Storage\"" && $(field 5 .next.action) == "\"fix-findings\"" ]]'
expect "hold: a PR held both ways shows its own hold; a PR in two lanes is in the first" \
	'[[ $(field 3 ".hold.since") == "\"2026-12-03\"" && $(field 3 ".hold.lane") == null && $(field 3 .lane) == "\"Storage\"" ]]'
expect "lanes: each PR its lane, null without one" '[[ $(field 4 .lane) == "\"Proxy\"" && $(field 4 .hold) == null ]]'
expect "lanes: the lanes in the config's order, the empty one too, with their holds" \
	'[[ $(jq -c .lanes <<<"$out") == "[{\"name\":\"Storage\",\"hold\":{\"note\":\"Q1\",\"since\":\"2026-12-02\"}},{\"name\":\"Proxy\",\"hold\":null},{\"name\":\"Empty\",\"hold\":null}]" ]]'
expect "hold: the held PRs last" \
	'[[ $(jq -c "[.prs[] | .hold != null]" <<<"$out") == "[false,true,true,true]" ]]'
status
expect "hold: the table says hold, and the hold and the lane on the ↳ line" \
	'[[ $(grep "o/r#1 " <<<"$out" | awk "{print \$1}") == hold && $(notes 1) == " ↳ on hold: after the migration" &&
		$(notes 5) == " ↳ on hold with its lane: Q1 · lane Storage" && $(notes 4) == " ↳ lane Proxy" ]]'
warm=1 status --short
expect "hold: --short leaves the held PRs out" '[[ $rc == 0 && -z "$out" ]]'
for eol in '\n' '\r\n' '\r'; do
	config "{\"hold\": [{\"pr\": \"github.com/o/r#1\", \"note\": \"after the migration${eol}and the | storage\"}]}"
	status
	expect "hold: a note's line breaks ($eol) are spaces on the ↳ line" \
		'[[ $(notes 1) == " ↳ on hold: after the migration and the | storage" ]]'
	status --md
	expect "hold: a note's line breaks ($eol) are <br> in --md, inside its row" \
		'[[ $(grep -c "o/r#1\]" <<<"$out") == 1 && $(grep "o/r#1\]" <<<"$out") == *"after the migration<br>and the \\| storage |" &&
			$out != *$'"'"'\r'"'"'* ]]'
done
# A held lane of thousands of PRs, with long notes: more than one argument can be (128 KiB on Linux, 1 MiB in all on
# macOS); status reads its holds from a file. #1 and #2 both have findings to fix: #2 is in the lane.
setup '[pr(1; {reviews: {nodes: [round(24; 2; "no") + on(1)]}}), pr(2; {reviews: {nodes: [round(24; 2; "no") + on(2)]}})]'
jq -n '{lanes: [{name: "Big", prs: [range(6000) | "github.com/o/r#\(. + 1000)"] + ["github.com/o/r#2"],
	hold: {note: ([range(200) | "x"] | add)}}]}' >"$stub/config/gh-pr-review/config.json"
status --json
expect "hold: a held lane of 6000 PRs" '[[ $rc == 0 && $(field 2 .hold.lane) == "\"Big\"" ]]'
warm=1 status --short
expect "hold: --short counts the PR not held, from the cache written with the big lane" '[[ $rc == 0 && $out == "⚑1" ]]'
config '{"hold": [{"pr": "github.com/o/r#1"}], "lanes": [{"name": "x", "prs": "github.com/o/r#3"}]}'
status --json
expect "hold: lanes of another shape are refused, with the file" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: the config'"'"'s hold must be"*"$stub/config/gh-pr-review/config.json" ]]'
config '{"hold": "github.com/o/r#1"}'
status --json
expect "hold: a hold of another shape is refused" '[[ $rc == 1 && $(cat "$stub/err") == "Error: the config'"'"'s hold must be"* ]]'

# ── Ignore: owner/repo, owner/*, owner/repo#N, each with an optional host/, compared in lowercase ──
repo() { echo "{repository: {nameWithOwner: \"$1\"}}"; }
setup "[pr(1; {}), pr(2; {}), pr(3; $(repo acme/x)), pr(4; $(repo Acme/Y)), pr(5; $(repo z/w)),
	pr(6; $(repo z/w) + {login: \"gm\"}), pr(7; $(repo q/Q) + {login: \"gm\"}), pr(8; $(repo q/q)),
	pr(9; $(repo k/k)), pr(10; $(repo k/k) + {login: \"gm\"}), pr(11; {author: {__typename: \"Bot\", login: \"ci\"}})]"
jq '.hosts["github.com"] |= .[:1]' <<<"$auth" >"$stub/auth.json"
config '{"ignore": ["o/r#2", "ACME/*", "github.com/z/w", "GHE.Example.com:443/q/Q", "K/k", "o/r#11", "x", "a/b/c/d"]}'
status --json
want="ghe.example.com/z/w#6,github.com/o/r#1,github.com/q/q#8"
expect "ignore: each form, host prefix and case; counted as ignored, before bots" \
	'[[ $rc == 0 && $(jq -r "[.prs[].key] | sort | join(\",\")" <<<"$out") == "$want" &&
		$(jq -c .hidden <<<"$out") == "{\"bots\":0,\"stale\":0,\"ignored\":8}" ]]'
status
expect "ignore: the table's last line counts them" \
	'[[ $(tail -1 <<<"$out") == "8 hidden: 8 ignored  (--all shows them)" ]]'
status --json --all
expect "--all: shows the ignored PRs, flagged ignored" \
	'[[ $(jq ".prs | length" <<<"$out") == 11 && $(jq -c .hidden <<<"$out") == "{\"bots\":0,\"stale\":0,\"ignored\":0}" &&
		$(jq -r "[.prs[] | select(.flags | index(\"ignored\")) | .key] | length" <<<"$out") == 8 &&
		$(jq -c "[.prs[] | select(.key == \"github.com/o/r#1\") | .flags[]]" <<<"$out") == "[]" ]]'
config '{"ignore": "o/r"}'
status --json
expect "ignore: a value that is not a list of strings is an error" '[[ $rc == 1 && $(cat "$stub/err") == *ignore* ]]'

# ── --mine and --reviewing ──
setup '[pr(1; {}), pr(2; bob + {roles: ["reviewer"]}), pr(3; bob + {roles: ["reviewed"]}),
	pr(4; {roles: ["author", "reviewed"]}), pr(5; bob + {roles: ["reviewer", "reviewed"]})]'
nums='[.prs[].key | sub(".*#"; "")] | sort | join(",")'
status --json --mine
expect "--mine: only the PRs I authored" '[[ $rc == 0 && $(jq -r "$nums" <<<"$out") == "1,4" ]]'
status --json --reviewing
expect "--reviewing: only the PRs I am asked to review or reviewed" \
	'[[ $rc == 0 && $(jq -r "$nums" <<<"$out") == "2,3,4,5" ]]'
status --json --mine --reviewing
expect "--mine and --reviewing: not both" '[[ $rc == 1 && -z $out && $(cat "$stub/err") == *--mine* ]]'

# ── gc_candidates: the review worktrees of merged or closed PRs, whose state one query per host tells ──
rm -rf "$stub/state"
setup '[pr(13; {author: {__typename: "Bot", login: "ci"}}), pr(19; {})]'
echo "$auth" >"$stub/auth.json"
status --json
expect "gc_candidates: no state folder, none, no query" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 0 && ! -s "$stub/gc.log" ]]'
for n in 10 11 12 13 18 19; do pr_state "github.com/o/r/$n"; done
pr_state github.com/o/r/14 gone
pr_state github.com/o/r/15 none
mkdir -p "$stub/state/github.com/o/r/17"
pr_state ghe.example.com/o/r/16
pr_state ghe.example.com/o/r/20
echo '{"github.com/o/r#10": "MERGED", "github.com/o/r#11": "CLOSED", "github.com/o/r#12": "OPEN",
	"github.com/o/r#14": "MERGED", "github.com/o/r#18": {"state": "MERGED", "login": "alt"},
	"ghe.example.com/o/r#16": "MERGED", "ghe.example.com/o/r#20": "CLOSED"}' >"$stub/states.json"
before=$(tree)
status --json
expect "gc_candidates: merged and closed, with a worktree; open, listed open, gone or no worktree are not" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 5 ]]'
expect "gc_candidates: one query per host for the PRs not listed open; one more for those the first account can't read" \
	'[[ $(cat "$stub/gc.log") == "ghe.example.com token=tok-gm ghe.example.com/o/r#16,ghe.example.com/o/r#20
github.com token=tok-me github.com/o/r#10,github.com/o/r#11,github.com/o/r#12,github.com/o/r#18
github.com token=tok-alt github.com/o/r#18" ]]'
expect "gc_candidates: read-only, but for status's cache" '[[ $(tree) == "$before" ]]'
status
gcline="5 review worktrees of merged or closed PRs: gh pr-review gc --dry-run says which it removes"
expect "table: the gc line, which leaves gc to decide" '[[ $(tail -1 <<<"$out") == "1 hidden: 1 bots  (--all shows them) · $gcline" ]]'
status --all
expect "table: the gc line alone" '[[ $(tail -1 <<<"$out") == "$gcline" ]]'
touch "$stub/fail.gc"
status --json
expect "gc_candidates: null when a query fails, with a warning; the accounts are still ok" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"HTTP 502"* &&
		$(jq "[.accounts[].ok] | all" <<<"$out") == true ]]'
status
expect "table: no gc line when it can't be told" '[[ $(tail -1 <<<"$out") == "1 hidden: 1 bots  (--all shows them)" ]]'
rm -rf "$stub/state" "$stub/wt"

# ── Credentials: a login whose token gh auth status says comes from the environment uses it, on that host only ──
envauth='{"hosts": {"github.com": [{"host": "github.com", "login": "ci", "active": true, "tokenSource": "GH_TOKEN"},
	{"host": "github.com", "login": "me", "tokenSource": "keyring"}],
	"ghe.example.com": [{"host": "ghe.example.com", "login": "gm", "active": true, "tokenSource": "GH_ENTERPRISE_TOKEN"}]}}'
setup '[pr(1; {login: "ci"}), pr(2; {}), pr(5; {login: "gm"})]'
echo "$envauth" >"$stub/auth.json"
touch "$stub/notoken.ci" "$stub/notoken.gm"
pr_state github.com/o/r/30
echo '{"github.com/o/r#30": "MERGED"}' >"$stub/states.json"
GH_TOKEN=env-ci GH_ENTERPRISE_TOKEN=env-gm status --json
expect "env login: a login whose token is only in the environment is read, with that token" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "github.com/ci/true,github.com/me/true,ghe.example.com/gm/true" &&
		$(jq -r "$keys" <<<"$out") == "ghe.example.com#5 gm author,github.com#1 ci author,github.com#2 me author" ]]'
expect "env login: its token on its own host only (its 4 calls, and gc's), no gh auth token for it; a stored login keeps its own" \
	'[[ $(grep -c "graphql --hostname github.com .*token=env-ci" "$stub/calls.log") == 5 &&
		$(grep -c "graphql --hostname ghe.example.com .*token=env-gm" "$stub/calls.log") == 4 &&
		$(grep -c "graphql --hostname github.com .*token=tok-me" "$stub/calls.log") == 4 &&
		$(grep "^api .*token=env-ci" "$stub/calls.log" | grep -vc -- "--hostname github.com ") == 0 &&
		$(grep "^api .*token=env-gm" "$stub/calls.log" | grep -vc -- "--hostname ghe.example.com ") == 0 &&
		$(grep -c "auth token .*--user ci\|auth token .*--user gm" "$stub/calls.log") == 0 ]]'
expect "env login: gc_candidates asks with the host's first account, the environment's token" \
	'[[ $(jq .gc_candidates <<<"$out") == 1 && $(cat "$stub/gc.log") == "github.com token=env-ci github.com/o/r#30" ]]'
jq '.hosts["github.com"] += [{host: "github.com", login: "CI", tokenSource: "keyring"}]' <<<"$envauth" >"$stub/auth.json"
GH_TOKEN=env-ci GH_ENTERPRISE_TOKEN=env-gm status --json
expect "env login: a login gh lists twice on a host (environment, stored) is one account, the first listed" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "github.com/ci/true,github.com/me/true,ghe.example.com/gm/true" ]]'
# A login named by -u or the config's list is read with its stored token only: gh auth status is never asked for it (it
# checks every host it knows), and one with only an environment token fails, with no call to any host.
echo "$envauth" >"$stub/auth.json"
nostored="no stored gh login for 'ci' on github.com (gh auth login); a login that only an environment token gives is read"
nostored+=" when status runs without -u or a config accounts list"
GH_TOKEN=env-ci GH_ENTERPRISE_TOKEN=env-gm status --json -u ci
expect "env login: -u ci with only an environment token fails, with why; exit 1" \
	'[[ $rc == 1 && $(jq -c "[.accounts[] | [.host, .user, .ok]]" <<<"$out") == "[[\"github.com\",\"ci\",false]]" &&
		$(jq -r ".accounts[0].error" <<<"$out") == "$nostored" ]]'
expect "env login: -u ci: gh auth status not asked, the stored token only, no call to any other host, nor a search" \
	'[[ $(grep -c "auth status" "$stub/calls.log") == 0 && $(grep -c graphql "$stub/calls.log") == 0 &&
		$(wc -l <"$stub/calls.log") -eq 1 && $(grep -c "^auth token --hostname github.com --user ci " "$stub/calls.log") == 1 ]]'
config '{"accounts": [{"user": "ci"}, {"user": "gm", "host": "ghe.example.com"}, {"user": "alice"}]}'
GH_TOKEN=env-ci GH_ENTERPRISE_TOKEN=env-gm status --json
expect "env login: the config's list too: its environment-only logins fail, a stored one is read; exit 1" \
	'[[ $rc == 1 && $(jq -r "$accounts" <<<"$out") == "github.com/ci/false,ghe.example.com/gm/false,github.com/alice/true" &&
		$(jq -r ".accounts[0].error" <<<"$out") == "$nostored" &&
		$(jq -r ".accounts[1].error" <<<"$out") == "no stored gh login for '"'"'gm'"'"' on ghe.example.com"* ]]'
expect "env login: the config's list: gh auth status not asked, no environment token used, alice's own on github.com" \
	'[[ $(grep -c "auth status" "$stub/calls.log") == 0 &&
		$(grep -c "^api .*token=env-" "$stub/calls.log") == 0 && $(grep -c -- "--hostname ghe.example.com" "$stub/calls.log") == 1 &&
		$(grep -c "graphql --hostname github.com --paginate .*token=tok-alice" "$stub/calls.log") == 3 ]]'
rm "$stub/config/gh-pr-review/config.json"
GH_TOKEN=env-ci GH_ENTERPRISE_TOKEN=env-gm status --json -u alice
expect "env login (control): -u alice with a stored token is read with it, gh auth status not asked" \
	'[[ $rc == 0 && $(jq -r "$accounts" <<<"$out") == "github.com/alice/true" && $(grep -c "auth status" "$stub/calls.log") == 0 &&
		$(grep -c "graphql --hostname github.com --paginate .*token=tok-alice" "$stub/calls.log") == 3 &&
		$(grep -c "^api .*token=env-" "$stub/calls.log") == 0 ]]'
rm -rf "$stub/state" "$stub/wt"

# ── gc_candidates: a host is asked only with an account of this run that read it, by the name gh takes; never with
# gh's own login ──
setup '[pr(1; {login: "alice"})]'
pr_state github.com/o/r/10
pr_state ghe.example.com/o/r/16
echo '{"github.com/o/r#10": "MERGED", "ghe.example.com/o/r#16": "MERGED"}' >"$stub/states.json"
GH_TOKEN=env-amb GH_ENTERPRISE_TOKEN=env-ent status --json -u alice
expect "gc hosts: -u alice on github.com, a GHE PR in the state folder: the GHE host gets no call, nor any other token" \
	'[[ $rc == 0 && $(grep -c -- "--hostname ghe.example.com" "$stub/calls.log") == 0 &&
		$(grep -c "token=env-ent\|graphql.*token=env-amb" "$stub/calls.log") == 0 && $(grep -c ghe.example.com "$stub/gc.log") == 0 ]]'
expect "gc hosts: gc_candidates null (it can't be told), a warning names the host; the account still ok" \
	'[[ $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"no account of this run read ghe.example.com"* &&
		$(jq -c "[.accounts[].ok]" <<<"$out") == "[true]" ]]'
rm -rf "$stub/state/ghe.example.com"
status --json -u alice
expect "gc hosts (control): the host of the account is asked with its token" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 1 && $(cat "$stub/gc.log") == "github.com token=tok-alice github.com/o/r#10" ]]'
rm -rf "$stub/state" "$stub/wt"
pr_state ghe.example.com:8443/o/r/7
pr_state ghe.example.com/o/r/16
echo '{"ghe.example.com/o/r#7": "MERGED", "ghe.example.com/o/r#16": "MERGED"}' >"$stub/states.json"
echo "$auth" >"$stub/auth.json"
status --json
expect "gc ports: a PR folder on a host with another port than https's: no call for it, on that host or without the port" \
	'[[ $rc == 0 && $(grep -c "#7" "$stub/gc.log") == 0 && $(grep -c -- "--hostname ghe.example.com:8443" "$stub/calls.log") == 0 ]]'
expect "gc ports: gc_candidates null, a warning names the host and its port" \
	'[[ $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"ghe.example.com:8443"* ]]'
rm -rf "$stub/state" "$stub/wt"

# ── gc_candidates: the state folder however it is spelled, and a pr.json that can't be read ──
setup '[pr(1; {})]'
pr_state github.com/o/r/10
pr_state github.com/o/r/11
echo '{"github.com/o/r#10": "MERGED", "github.com/o/r#11": "CLOSED"}' >"$stub/states.json"
ln -s "$stub/state" "$stub/state-link"
for spelling in "$stub/state" "$stub/state/" "$stub/state-link" "$stub/state-link/" "$stub/./state"; do
	statedir=$spelling status --json
	label="gc root: <stub>${spelling#"$stub"}: the same count"
	[[ $spelling != "$stub/state" && $spelling != "$stub/./state" ]] || label="$label (control)"
	expect "$label" \
		'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 2 && ! -s "$stub/err" ]]'
done
mkdir -p "$stub/elsewhere/o/r"
mv "$stub/state/github.com/o/r/11" "$stub/elsewhere/o/r/11"
mv "$stub/state/github.com/o" "$stub/state/github.com/o.old"
ln -s "$stub/elsewhere/o" "$stub/state/github.com/o"
mv "$stub/state/github.com/o.old/r/10" "$stub/elsewhere/o/r/10"
status --json
expect "gc root: a PR folder under a link in the state folder counts, as gc walks it" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 2 && ! -s "$stub/err" ]]'
rm "$stub/state/github.com/o"
mv "$stub/elsewhere/o" "$stub/state/github.com/o"
rm -rf "$stub/elsewhere" "$stub/state/github.com/o.old"
statedir="$stub/nowhere" status --json
expect "gc root (control): no state folder, 0 and no warning" '[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 0 && ! -s "$stub/err" ]]'
rm -rf "$stub/nowhere"
ln -s "$stub/nowhere" "$stub/state-dangling"
statedir="$stub/state-dangling" status --json
expect "gc root: a link to no folder is there, and can't be entered: null, a warning" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"state-dangling"* ]]'
chmod 000 "$stub/state"
status --json
expect "gc root (control): a state folder that can't be entered: null, a warning" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"$stub/state"* ]]'
chmod 700 "$stub/state"
rm "$stub/state-link" "$stub/state-dangling"
echo '{"worktree": ' >"$stub/state/github.com/o/r/11/pr.json"
status --json
expect "gc pr.json: one that is not JSON is named on stderr, and gc_candidates is null; the accounts still ok" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"$stub/state/github.com/o/r/11/pr.json"* &&
		$(jq -c "[.accounts[].ok]" <<<"$out") == "[true]" && ! -s "$stub/gc.log" ]]'
echo '[]' >"$stub/state/github.com/o/r/11/pr.json"
status --json
expect "gc pr.json: one that is not one object: the same" \
	'[[ $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"github.com/o/r/11/pr.json"* ]]'
pr_state github.com/o/r/11
chmod 000 "$stub/state/github.com/o/r/11/pr.json"
status --json
expect "gc pr.json: one that can't be read: the same" \
	'[[ $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"github.com/o/r/11/pr.json"* ]]'
chmod 600 "$stub/state/github.com/o/r/11/pr.json"
pr_state github.com/o/r/11 none
status --json
expect "gc pr.json (control): one read that names no worktree is not counted, and the count stands" \
	'[[ $(jq .gc_candidates <<<"$out") == 1 && ! -s "$stub/err" ]]'
rm -rf "$stub/state" "$stub/wt"

# ── gc_candidates: a PR the account can't read (an error on its alias) is asked again with the next account; the PRs it
# read stand; one no account reads, or an error on the whole query, can't be told ──
setup '[pr(1; {}), pr(2; {login: "alt"})]'
jq '.hosts |= {"github.com": .["github.com"]}' <<<"$auth" >"$stub/auth.json"
for n in 10 11 18 19; do pr_state "github.com/o/r/$n"; done
echo '{"github.com/o/r#10": "MERGED", "github.com/o/r#11": "OPEN",
	"github.com/o/r#18": {"state": "CLOSED", "login": "alt", "error": "FORBIDDEN"},
	"github.com/o/r#19": {"state": "MERGED", "login": "alt"}}' >"$stub/states.json"
status --json
expect "gc aliases: FORBIDDEN on one PR: the next account is asked for the ones the first could not read, and counts them" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == 3 && ! -s "$stub/err" &&
		$(cat "$stub/gc.log") == "github.com token=tok-me github.com/o/r#10,github.com/o/r#11,github.com/o/r#18,github.com/o/r#19
github.com token=tok-alt github.com/o/r#18,github.com/o/r#19" ]]'
echo '{"github.com/o/r#10": "MERGED", "github.com/o/r#11": "OPEN", "github.com/o/r#18": "CLOSED",
	"github.com/o/r#19": {"state": "MERGED", "login": "carol"}}' >"$stub/states.json"
status --json
expect "gc aliases: a PR no account can read: null (it can't be told), a warning names it; each account asked once" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"github.com/o/r#19"* &&
		$(wc -l <"$stub/gc.log") -eq 2 && $(tail -1 "$stub/gc.log") == "github.com token=tok-alt github.com/o/r#19" ]]'
echo '{"github.com/o/r#10": "MERGED", "github.com/o/r#11": "OPEN", "github.com/o/r#18": "CLOSED",
	"github.com/o/r#19": "MERGED"}' >"$stub/states.json"
touch "$stub/gc.limit"
status --json
expect "gc aliases (control): an error on the whole query, even with data: null, a warning; not asked again" \
	'[[ $rc == 0 && $(jq .gc_candidates <<<"$out") == null && $(cat "$stub/err") == *"API rate limit exceeded"* &&
		$(wc -l <"$stub/gc.log") -eq 1 ]]'
rm "$stub/gc.limit"
status --json
expect "gc aliases (control): all read by the first account: one query" \
	'[[ $(jq .gc_candidates <<<"$out") == 3 && $(wc -l <"$stub/gc.log") -eq 1 ]]'
rm -rf "$stub/state" "$stub/wt"

# ── The cache: <state>/status-cache.json, by account and PR ID + updatedAt ──
rm -rf "$stub/state"
cache=$stub/state/status-cache.json
nojson() { jq -S 'del(.generated_at)' <<<"$1"; }
setup '[pr(1; {}), pr(2; bob + {roles: ["reviewer"]}),
	pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}}),
	pr(4; {reviews: {nodes: [round(30; 2; "no")]}}), pr(5; {author: {__typename: "Bot", login: "ci"}})]'
status --json
cold=$out
expect "cache: a cold run reads every PR, and writes the cache" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P2,P3,P4,P5" && -f "$cache" ]]'
expect "cache: mode 0600, and no temporary file left" \
	'[[ $(ls -l "$cache" | cut -c1-10) == "-rw-------" && -z $(find "$stub/state" -name ".status-*") ]]'
warm=1 status --json
expect "cache: a warm run reads no PR's data again: the searches only" \
	'[[ $rc == 0 && ! -s "$stub/nodes.log" && $(wc -l <"$stub/calls.log") -eq 5 ]]'
expect "cache: the warm run prints what the cold one did" '[[ "$(nojson "$out")" == "$(nojson "$cold")" ]]'
status
cold=$out
warm=1 status
expect "cache: the same table, warm or cold" '[[ $rc == 0 && ! -s "$stub/nodes.log" && "$out" == "$cold" ]]'
jq '.P2 |= (.updatedAt = (now | floor | todate) | .title = "PR 2, new") | .P1.title = "PR 1, new"
	| .P3.commits.nodes[0].commit.statusCheckRollup.state = "FAILURE"' "$stub/prs.json" >"$stub/p" &&
	mv "$stub/p" "$stub/prs.json"
warm=1 status --json
expect "cache: a PR whose updatedAt moved is read again, and only it" \
	'[[ $(cat "$stub/nodes.log") == "P2" && $(field 2 .title) == "\"PR 2, new\"" ]]'
expect "cache: its checks come from the search, fresh: they don't move updatedAt" \
	'[[ $(field 1 .title) == "\"PR 1\"" && $(field 3 .checks) == "\"failure\"" && $(turn 3) == "me: checks fail" ]]'
jq '.P3.commits.nodes[0].commit.statusCheckRollup.state = "SUCCESS"' "$stub/prs.json" >"$stub/p" &&
	mv "$stub/p" "$stub/prs.json"
jq '(.accounts[0].prs[] | select(.node.id == "P4")) |= (.fetched_at = 0 | .records[0].approach = "kept")' "$cache" \
	>"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json
expect "cache: a PR read over an hour ago is read again; its records stay while its reviews are the same" \
	'[[ $(cat "$stub/nodes.log") == "P4" && $(field 4 ".rounds[0].approach") == "\"kept\"" ]]'
# A round posted from here (its folder renamed round-K) that the cache entry was read before: GitHub's search can give
# the PR's old updatedAt for a minute or more after it, so the entry does not hold.
local_dirs=("$stub/state/github.com/o/r/4/round-2" "$stub/state/github.com/o/r/4/preview-1" "$stub/state/github.com/o/r/1/run-1")
mkdir -p "${local_dirs[@]}"
warm=1 status --json
expect "cache: a PR with a round posted from here after it was read is read again, and only it" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P4" &&
		$(jq "[.accounts[0].prs[] | select(.node.id == \"P4\") | .local_round] == [2]" "$cache") == true ]]'
warm=1 status --json
expect "cache: once read after that round, it holds again" '[[ $rc == 0 && ! -s "$stub/nodes.log" ]]'
mkdir -p "$stub/state/github.com/o/r/4/round-1"
warm=1 status --json
expect "cache: an older round's folder does not read it again" '[[ $rc == 0 && ! -s "$stub/nodes.log" ]]'
jq '(.accounts[0].prs[] | select(.node.id == "P4")) |= del(.local_round)' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json
expect "cache: an entry without local_round, from before it, is read again when a round was posted from here" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P4" ]]'
rm -rf "${local_dirs[@]}" "$stub/state/github.com/o/r/4/round-1"
warm=1 status --json --refresh
expect "--refresh: every PR read again, the cache rewritten" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P2,P3,P4,P5" && $(field 1 .title) == "\"PR 1, new\"" &&
		$(field 4 ".rounds[0].approach") == "\"sound\"" &&
		$(jq -r "[.accounts[0].prs[].node.title] | sort | .[0]" "$cache") == "PR 1, new" ]]'
last=$out
warm=1 status --json --cached
expect "--cached: the last result, with its time, and no gh call" \
	'[[ $rc == 0 && ! -s "$stub/calls.log" && "$(nojson "$out")" == "$(nojson "$last")" &&
		$(jq -r .generated_at <<<"$out") == "$(jq -r .generated_at "$cache")" ]]'
warm=1 status --json --cached --all
expect "--cached --all: the hidden PRs too" '[[ $rc == 0 && ! -s "$stub/calls.log" && $(field 5 .key) != "" ]]'
warm=1 status --json --cached --reviewing
expect "--cached --reviewing: the filter applies" \
	'[[ $(jq -c "[.prs[].key | sub(\".*#\"; \"\")]" <<<"$out") == "[\"2\"]" ]]'
warm=1 status --cached
expect "--cached: the table says when it was made, on its last line" \
	'[[ $rc == 0 && ! -s "$stub/calls.log" &&
		$(tail -1 <<<"$out") == "1 hidden: 1 bots  (--all shows them) · cached, from "* ]]'
warm=1 status --cached --md
expect "--cached --md: the Markdown table, its last line says when it was made, no gh call" \
	'[[ $rc == 0 && ! -s "$stub/calls.log" && $(grep -c "^| " <<<"$out") -ge 3 &&
		$(tail -1 <<<"$out") == "1 hidden: 1 bots  (--all shows them) · cached, from "* ]]'
warm=1 status --short
expect "--short: my moves now and my PRs to merge, from the cache, no gh call" \
	'[[ $rc == 0 && ! -s "$stub/calls.log" && "$out" == "⚑2 ✓1" && ! -s "$stub/err" ]]'
warm=1 status --json --cached --stale-days 0
expect "--cached: stale is told when printed" \
	'[[ $(jq -c .hidden <<<"$out") == "{\"bots\":1,\"stale\":4,\"ignored\":0}" ]]'
warm=1 status --json --stale-days 0
expect "cache: stale is told when printed, on a warm run too" \
	'[[ ! -s "$stub/nodes.log" && $(jq -c .hidden <<<"$out") == "{\"bots\":1,\"stale\":4,\"ignored\":0}" ]]'
warm=1 status --cached -u me
expect "--cached: -u can't be used with it" '[[ $rc == 1 && ! -s "$stub/calls.log" ]]'
expect "cache: no token in it" '[[ -z $(grep -l -E "tok-|env-" "$stub/state"/status-*) ]]'
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "tokenSource": "GH_TOKEN"}]}}' >"$stub/auth.json"
GH_TOKEN=env-me status --json
expect "cache: an environment token is named, not written" \
	'[[ $rc == 0 && $(grep -c "env-me" "$stub/calls.log") -ge 3 &&
		-z $(grep -l -E "tok-|env-" "$stub/state"/status-*) &&
		$(jq -r ".accounts[0].source" "$cache") == GH_TOKEN ]]'
rm "$stub/auth.json"
echo '{"accounts": [' >"$cache"
warm=1 status --json
expect "cache: a corrupt one is ignored with a warning, and rewritten" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P2,P3,P4,P5" && $(cat "$stub/err") == "Warning: "*"$cache"* &&
		$(jq -r .schema "$cache") == 1 ]]'
echo '{"accounts": [' >"$cache"
warm=1 status --cached
expect "--cached: a corrupt cache is an error" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: "*"$cache"* ]]'
status --json
jq '.schema = 99' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json
expect "cache: one of another schema is ignored" '[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P2,P3,P4,P5" ]]'
jq '.schema = 99' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json --cached
expect "--cached: a cache of another schema is an error" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: "* ]]'
status --json
jq '.tool = "other"' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json
expect "cache: one from other code (lib/) is not reused" '[[ $(cat "$stub/nodes.log") == "P1,P2,P3,P4,P5" ]]'
rm -f "$cache"
mkdir "$cache"
warm=1 status --json
expect "cache: a write that fails is a warning, and leaves no file" \
	'[[ $rc == 0 && $(cat "$stub/err") == "Warning: "*"$cache"* && -z $(ls -A "$cache") &&
		-z $(find "$stub/state" -name ".status-*") ]]'
rmdir "$cache"
status --json
chmod 500 "$stub/state"
cp "$cache" "$stub/c"
warm=1 status --json --refresh
expect "cache: a state folder it can't write to: a warning, the cache as it was" \
	'[[ $rc == 0 && $(cat "$stub/err") == "Warning: "* && $(cat "$cache") == "$(cat "$stub/c")" ]]'
chmod 700 "$stub/state"
rm -f "$stub/c"
touch "$stub/fail.author"
status --json
warm=1 status --short
expect "--short: an account that failed is marked" '[[ "$out" == *"✗" ]]'
setup '[pr(80; {comments: {nodes: ([{createdAt: ago(30), body: "hm", author: {__typename: "User", login: "carol"}}]
	+ [range(100) | {createdAt: ago(10), body: "hm", author: {__typename: "User", login: "me"}}])},
	commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "FAILURE"}}}]}})]'
status --json
jq '.P80.commits.nodes[0].commit.statusCheckRollup.state = "SUCCESS"' "$stub/prs.json" >"$stub/p" &&
	mv "$stub/p" "$stub/prs.json"
warm=1 status --json
expect "cache: checks that pass now, on a PR from the cache, read the older comments its turn needs" \
	'[[ ! -s "$stub/nodes.log" && $(cut -d" " -f1 "$stub/pages.log") == P80 &&
		$(turn 80) == "me: carol commented after your last push" ]]'
# A repository whose name starts with a dot (.github): its round folder counts too.
setup '[pr(81; {url: "https://github.com/o/.github/pull/81", repository: {nameWithOwner: "o/.github"}})]'
status --json
mkdir -p "$stub/state/github.com/o/.github/81/round-1"
warm=1 status --json
expect "cache: a round posted from here on a .github repository reads its PR again" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P81" && $(jq -r ".prs[0].key" <<<"$out") == "github.com/o/.github#81" ]]'
rm -rf "$stub/state/github.com/o/.github"
# ── The cache: an account or PR entry of the wrong shape is not reused: a warning, and every PR read ──
rm -rf "$stub/state"
setup '[pr(1; {}), pr(2; bob + {roles: ["reviewer"]}),
	pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}})]'
status --json
cold=$out coldrc=$rc
cp "$cache" "$stub/c0"
for bad in '.accounts[0].prs += [null]' '.accounts[0].prs = "x"' '.accounts[0].prs[0] |= del(.node)' \
	'.accounts[0].prs[0].node.id = 7' '.accounts[0].prs[0].reviews = null' '.accounts[0].prs[0].fetched_at = "x"' \
	'.accounts[0] = 3' '.accounts[0].keyhost = null'; do
	jq "$bad" "$stub/c0" >"$cache"
	warm=1 status --json
	expect "cache shape: $bad: a warning, every PR read, the cold run's result and exit" \
		'[[ $rc == "$coldrc" && $(cat "$stub/nodes.log") == "P1,P2,P3" && "$(nojson "$out")" == "$(nojson "$cold")" &&
			$(cat "$stub/err") == "Warning: "*"$cache"* ]]'
done
jq '.accounts[0].prs += [null]' "$stub/c0" >"$cache"
warm=1 status --json --cached
expect "cache shape: --cached refuses one with null among an account's PRs" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: "*"$cache"*"(run gh pr-review status)" ]]'
# A jq that fails on the command that matches the search's PRs to the cache's entries.
mkdir "$stub/jqfail"
printf '#!/usr/bin/env bash\ncase "$*" in *"--argjson age"*) exit 5 ;; esac\nexec %q "$@"\n' "$(command -v jq)" \
	>"$stub/jqfail/jq"
chmod +x "$stub/jqfail/jq"
cp "$stub/c0" "$cache"
PATH="$stub/jqfail:$PATH" warm=1 status --json
expect "cache: matching the searches to it fails: a warning, every PR read, the cold run's result" \
	'[[ $rc == "$coldrc" && $(cat "$stub/nodes.log") == "P1,P2,P3" && "$(nojson "$out")" == "$(nojson "$cold")" &&
		$(cat "$stub/err") == "Warning: "* ]]'
cp "$stub/c0" "$cache"
warm=1 status --json
expect "cache shape (control): the cache as written is reused, without a warning" \
	'[[ $rc == 0 && ! -s "$stub/nodes.log" && ! -s "$stub/err" && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
rm -rf "$stub/jqfail" "$stub/c0"
# ── The cache: a PR read with an error on one of its fields is listed, but read again on the next run ──
rm -rf "$stub/state"
setup '[pr(1; {}), pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}})]'
status --json
cold=$out
echo '{"P3": "reviewDecision"}' >"$stub/errors.nodes"
status --json
expect "partial node (control): an error on a field of a PR: the run fails, and the PR is listed" \
	'[[ $rc == 1 && $(field 3 .key) != "" && $(turn 3) != "merge: "* ]]'
rm "$stub/errors.nodes"
warm=1 status --json
expect "partial node: the error gone, the next run reads that PR again, and only it: the cold run's result and exit" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P3 && $(turn 3) == "merge: "* && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
echo "Something went wrong" >"$stub/errors.batch"
status --json
expect "partial batch (control): an error on no PR: the run fails" '[[ $rc == 1 ]]'
rm "$stub/errors.batch"
warm=1 status --json
expect "partial batch: the next run reads every PR of that query again" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P1,P3 && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
touch "$stub/fail.nodes"
status --json
expect "partial batch (control): gh fails after the data, without errors: the run fails" '[[ $rc == 1 ]]'
rm "$stub/fail.nodes"
warm=1 status --json
expect "partial batch: gh failed without errors: the next run reads every PR of that query again" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P1,P3 && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
warm=1 status --json
expect "partial node (control): a run without errors is reused by the next" '[[ $rc == 0 && ! -s "$stub/nodes.log" ]]'
# ── The cache: a PR more than one search finds: their updatedAt differ, it is read again; their checks differ (the
# searches run at once: none of them is the latest), it is read again, and only it; else their checks ──
rm -rf "$stub/state"
setup '[pr(6; {roles: ["author", "reviewed"], reviewDecision: "APPROVED",
	reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}}),
	pr(7; {roles: ["author", "reviewed"], reviewDecision: "APPROVED",
	reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}}), pr(8; {})]'
status --json
expect "searches (control): approved, checks green" '[[ $rc == 0 && $(turn 6) == "merge: approved by bob · checks green" ]]'
jq '{P6: .P6 | {updatedAt, commits}}' "$stub/prs.json" >"$stub/seen.author.json"
jq '.P6 |= (.updatedAt = (now | floor | todate) | .commits.nodes[0].commit.statusCheckRollup.state = "FAILURE")' \
	"$stub/prs.json" >"$stub/p" && mv "$stub/p" "$stub/prs.json"
warm=1 status --json
warmout=$out warmrc=$rc
status --json
expect "searches: the author search sees the old updatedAt, a later one the new: the PR is read again, as cold" \
	'[[ $warmrc == "$rc" && $(turn 6) == "me: checks fail" && "$(nojson "$warmout")" == "$(nojson "$out")" ]]'
cold=$out
rm "$stub/seen.author.json"
# The checks of P6 as a search for <role> sees them: <state>, on the last commit, or on [another last commit] (a date).
seen() { # <role> <state> [another last commit]
	jq --arg s "$2" --arg c "${3:-}" '{P6: {commits: (.P6.commits | .nodes[0].commit.statusCheckRollup.state = $s
		| if $c == "" then . else .nodes[0].commit.committedDate = $c end)}}' "$stub/prs.json" >"$stub/seen.$1.json"
}
seen reviewed SUCCESS
warm=1 status --json
expect "searches: the same updatedAt, the last search's checks green and stale: P6 is read again, only it, as cold" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P6 && $(turn 6) == "me: checks fail" &&
		"$(nojson "$out")" == "$(nojson "$cold")" ]]'
jq '.P6.commits.nodes[0].commit.statusCheckRollup.state = "SUCCESS"' "$stub/prs.json" >"$stub/p" &&
	mv "$stub/p" "$stub/prs.json"
rm "$stub/seen.reviewed.json"
status --json
cold=$out
seen reviewed FAILURE
warm=1 status --json
expect "searches: the same updatedAt, the last search's checks red and stale: P6 is read again, only it, as cold" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P6 && $(turn 6) == "merge: approved by bob · checks green" &&
		"$(nojson "$out")" == "$(nojson "$cold")" ]]'
seen reviewed SUCCESS 2020-01-01T00:00:00Z
warm=1 status --json
expect "searches: the same updatedAt and checks, another last commit: P6 is read again, only it" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == P6 && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
rm "$stub/seen.reviewed.json"
warm=1 status --json
expect "searches (control): the same updatedAt and checks: no PR read again" \
	'[[ $rc == 0 && ! -s "$stub/nodes.log" && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
# ── The cache: one file, one run's result: --short and --cached say the same, --cached reads it once ──
rm -rf "$stub/state"
setup '[pr(1; {}), pr(2; bob + {roles: ["reviewer"]}),
	pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}})]'
status --json
first=$out
cp "$cache" "$stub/c1"
touch "$stub/fail.author"
warm=1 status --json
rm "$stub/fail.author"
expect "snapshot: one file, no other" '[[ $(ls -A "$stub/state") == status-cache.json ]]'
# Run A's result renamed in after run B's: what --short and --cached print is A's.
mv "$stub/c1" "$cache"
warm=1 status --short
expect "snapshot: --short prints the result in place" '[[ $rc == 0 && "$out" == "⚑1 ✓1" && ! -s "$stub/err" ]]'
warm=1 status --json --cached
expect "snapshot (control): --cached prints the same result" \
	'[[ $rc == 0 && "$(nojson "$out")" == "$(nojson "$first")" ]]'
# A cache that a reader can open once only: a FIFO that gives the result, then, a second later, a file that is not one.
cp "$cache" "$stub/c1"
rm "$cache"
mkfifo "$cache"
(
	v=$(cat "$stub/c1")
	printf '%s\n' "$v" >"$cache"
	sleep 1
	printf 'x\n' >"$cache"
) &
writer=$!
warm=1 status --json --cached
kill "$writer" 2>/dev/null || true
wait "$writer" 2>/dev/null || true
expect "snapshot: --cached opens the cache once" \
	'[[ $rc == 0 && "$(nojson "$out")" == "$(nojson "$first")" && ! -s "$stub/err" ]]'
rm -f "$cache" "$stub/c1"
# ── The cache: one of another schema, or from other code, is not reused: a warning each, and --cached refuses it ──
rm -rf "$stub/state"
setup '[pr(1; {}), pr(3; {reviewDecision: "APPROVED", reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}})]'
status --json
cold=$out
sed -e 's/"tool":"[^"]*"/"tool":"other"/' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --short
expect "other code (control): --short prints its line, a result of that code" '[[ $rc == 0 && "$out" == "✓1" ]]'
warm=1 status --json --cached
expect "other code: --cached refuses it, and says what to run" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: "*"$cache (run gh pr-review status)" ]]'
warm=1 status --json
expect "other code: a run says, on one line, that it ignores it, and reads every PR" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P3" && $(wc -l <"$stub/err") -eq 1 &&
		$(cat "$stub/err") == "Warning: "*"other code"*"$cache" && "$(nojson "$out")" == "$(nojson "$cold")" ]]'
jq '.schema = 99' "$cache" >"$stub/c" && mv "$stub/c" "$cache"
warm=1 status --json
expect "another schema: a run says, on one line, that it ignores it, and reads every PR" \
	'[[ $rc == 0 && $(cat "$stub/nodes.log") == "P1,P3" && $(wc -l <"$stub/err") -eq 1 &&
		$(cat "$stub/err") == "Warning: "*"format"*"$cache" ]]'
warm=1 status --json
expect "other code (control): the cache it wrote is reused, without a warning" '[[ ! -s "$stub/nodes.log" && ! -s "$stub/err" ]]'
# ── --short: the counts of status without options, whatever the run's --stale-days ──
rm -rf "$stub/state"
setup '[pr(2; bob + {roles: ["reviewer"]})]'
status --json --stale-days 0
expect "--short --stale-days (control): the run hides the PR as stale" '[[ $(jq .hidden.stale <<<"$out") == 1 ]]'
warm=1 status --short
expect "--short: a run with --stale-days 0 still counts the default view: my turn on the review requested" \
	'[[ $rc == 0 && "$out" == "⚑1" ]]'
# My own Ready round after my push, nobody asked to review: my turn, but not a move to make now (Find a reviewer).
rm -rf "$stub/state"
setup '[pr(1; {reviews: {nodes: [rv("me"; "COMMENTED"; 24)
	+ {body: gen(marker(0; "yes") + {ready_overridden: false})}]}})]'
status --json
expect "--short (control): my turn, and a hand-off next" \
	'[[ $(turn 1) == "me: round 1 after your last push" && $(field 1 .next.stage) == "\"hand\"" ]]'
warm=1 status --short
expect "--short: counts the next action, not the turn: nothing now" '[[ $rc == 0 && -z "$out" ]]'
# ── The cache: the PRs read again are matched to their cache entries in one pass, however many ──
rm -rf "$stub/state"
setup '[range(1; 7) as $n | pr($n; {reviews: {nodes: [round(30; 2; "no")]}})]'
status --json
cp "$cache" "$stub/c0"
# A jq that logs each call, one line each.
mkdir "$stub/jqlog"
printf '#!/usr/bin/env bash\necho "$*" | tr "\\n" " " >>%q\necho >>%q\nexec %q "$@"\n' "$stub/jq.log" "$stub/jq.log" \
	"$(command -v jq)" >"$stub/jqlog/jq"
chmod +x "$stub/jqlog/jq"
reads() { # <N> → n: the calls that read the account's cache entries, on a run that reads its first N PRs again
	jq --argjson n "$1" '(.accounts[0].prs[] | select(.node.number <= $n)) |= (.fetched_at = 0
		| .records[0].approach = "kept")' "$stub/c0" >"$cache"
	: >"$stub/jq.log"
	PATH="$stub/jqlog:$PATH" warm=1 status --json
	n=$(grep -c "cached.jsonl" "$stub/jq.log" || true)
}
reads 1
one=$n
expect "refetch join (control): one PR read again keeps its records" \
	'[[ $(cat "$stub/nodes.log") == P1 && $(field 1 ".rounds[0].approach") == "\"kept\"" ]]'
reads 6
six=$n
expect "refetch join (control): six PRs read again keep their records" \
	'[[ $(cat "$stub/nodes.log") == P1,P2,P3,P4,P5,P6 && $(jq "[.prs[].rounds[0].approach] | unique" -c <<<"$out") == "[\"kept\"]" ]]'
expect "refetch join: the cache's entries are read as often for six PRs read again as for one" \
	'[[ $one == "$six" && $one -ge 1 ]]'
rm -rf "$stub/jqlog" "$stub/jq.log" "$stub/c0"
# Over 100 reviews (read from REST), and reviews that changed: the records stand only while the reviews are the same.
rm -rf "$stub/state"
setup '[pr(9; {reviews: {totalCount: 101, nodes: []}}), pr(10; {reviews: {nodes: [round(30; 2; "no")]}})]'
jq -n -L "$stub" -L "$root/lib" 'include "t"; include "status"; {"9": [round(30; 2; "no") | status_review]}' \
	>"$stub/rest.json"
status --json
expire() { # the cache's PRs read over an hour ago, their first round's approach "kept"
	jq '.accounts[0].prs[] |= (.fetched_at = 0 | .records[0].approach = "kept")' "$cache" >"$stub/c" &&
		mv "$stub/c" "$cache"
}
expire
warm=1 status --json
expect "refetch join (control): over 100 reviews, or not, the same reviews: the records stand" \
	'[[ $(cat "$stub/nodes.log") == P10,P9 && $(field 9 ".rounds[0].approach") == "\"kept\"" &&
		$(field 10 ".rounds[0].approach") == "\"kept\"" ]]'
jq -L "$stub" -L "$root/lib" 'include "t"; include "status"; .["9"] += [rv("bob"; "COMMENTED"; 5) | status_review]' \
	"$stub/rest.json" >"$stub/r" && mv "$stub/r" "$stub/rest.json"
jq -L "$stub" 'include "t"; .P10.reviews.nodes += [rv("bob"; "COMMENTED"; 5)] | .P10.reviews.totalCount = 2' \
	"$stub/prs.json" >"$stub/p" && mv "$stub/p" "$stub/prs.json"
expire
warm=1 status --json
expect "refetch join (control): over 100 reviews, or not, a review more: the records are worked out again" \
	'[[ $(cat "$stub/nodes.log") == P10,P9 && $(field 9 ".rounds[0].approach") == "\"sound\"" &&
		$(field 10 ".rounds[0].approach") == "\"sound\"" ]]'
rm -f "$stub/rest.json"
rm -rf "$stub/state"
warm=1 status --short
expect "--short: nothing without a cache, no gh call" \
	'[[ $rc == 0 && -z "$out" && ! -s "$stub/err" && ! -s "$stub/calls.log" ]]'
warm=1 status --cached
expect "--cached: no cache is an error" \
	'[[ $rc == 1 && -z "$out" && $(cat "$stub/err") == "Error: "* && ! -s "$stub/calls.log" ]]'

finished=true
exit "$fail"
