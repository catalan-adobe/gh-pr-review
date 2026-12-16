#!/usr/bin/env bash
# Runs `gh pr-review shepherd` with stub gh and pi: the proposal store, the inbox, reject and edit; which PRs it looks
# at and the change keys; the pi call (its prompt, guards and the check of its reply); and approve's executor, with its
# hard limits. Nothing reaches GitHub or a model.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stubs.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_PR_REVIEW_SHEPHERD GH_PR_REVIEW_MODEL
unset GH_PR_REVIEW_USER XDG_STATE_HOME GH_HOST
stub=$(mktemp -d)
stub=$(cd -P "$stub" && pwd -P)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
export HOME="$stub/home" XDG_CONFIG_HOME="$stub/config" GH_PR_REVIEW_STATE="$stub/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME"
: >"$stub/err"

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n' "$out" | sed 's/^/     | /'
		sed 's/^/     ! /' "$stub/err"
		fail=1
	fi
}
# Runs bash code with lib/ loaded: out, rc; stderr in $stub/err.
lib() { # <code> [<arg>...]
	out=$(LIB_DIR="$root/lib" bash -c 'set -euo pipefail
		for f in "$LIB_DIR"/*.sh; do source "$f"; done
		'"$1" _ "${@:2}" 2>"$stub/err") && rc=0 || rc=$?
}
# Runs gh-pr-review shepherd <args>: out, rc; stderr in $stub/err. PATH starts with $stub/bin (the stubs).
shep() { # <arg>...
	out=$(PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" shepherd "$@" 2>"$stub/err") && rc=0 || rc=$?
}
# A proposal as the shepherd stores it, before its id: PR o/r#<N>, <action>.
prop() { # <N> <action> [<created_at>]
	jq -n --argjson n "$1" --arg a "$2" --arg at "${3:-2026-11-26T09:12:00Z}" '
		{pr: {key: "github.com/o/r#\($n)", url: "https://github.com/o/r/pull/\($n)", title: "PR \($n)",
			host: "github.com", owner: "o", repo: "r", number: $n},
		account: {host: "github.com", user: "me"}, model: "azure-anthropic/claude-opus-5-5-fast",
		change_key: {head: "head\($n)", rounds: 2, last_human_review: null, label: "churning"},
		why: ["churning"], created_at: $at,
		proposal: ({action: $a, reason: "because \($n)"}
			+ if $a == "issue.follow-ups" then {issue: {title: "Follow-ups for #\($n)", body: "- [ ] F1 a.sh:1 x"}}
			elif $a == "none" then {} else {body: "Hello **\($n)**", reviewers: []} end)}'
}
# Stores a proposal: out is its file.
store() { # <N> <action> <hhmmss>
	lib 'shepherd_store "$1" "$2" "$3"' "$(prop "$1" "$2" "2026-11-26T${3:0:2}:${3:2:2}:${3:4:2}Z")" \
		"20261126T${3}Z" "261126T$3"
}
field() { jq -r "$2" "$1"; }
# shellcheck disable=SC2012 # a mode, from ls
perms() { ls -ld "$1" | cut -c1-10; }

# ── The store ──
store 42 comment.loop-check 091200
f42=$out
expect "store: the proposal file, in the PR's shepherd folder" \
	'[[ $rc == 0 && $f42 == "$stub/state/github.com/o/r/42/shepherd/20261126T091200Z-comment.loop-check.json" ]]'
expect "store: id <repo>-<N>-<yymmdd>T<HHMMSS>, pending, schema 1" \
	'[[ $(field "$f42" "[.id, .state, .schema] | join(\" \")") == "r-42-261126T091200 pending 1" ]]'
md42=$(field "$f42" .md_path)
expect "store: the .md next to it" '[[ $md42 == "${f42%.json}.md" && -f $md42 ]]'
expect "store: the .md is the text, the footer, then the marker" \
	'[[ $(head -n 1 "$md42") == "Hello **42**" && $(tail -n 1 "$md42") == "<!-- gh-pr-review shepherd id=r-42-261126T091200 -->" &&
		$(tail -n 2 "$md42" | head -n 1) == "*Drafted by gh pr-review shepherd · Prepared with AI assistance · Claude Opus · approved by a person before posting*" ]]'
expect "store: files 0600, folder 0700" \
	'[[ $(perms "$f42") == "-rw-------" && $(perms "$md42") == "-rw-------" && $(perms "${f42%/*}") == drwx------ ]]'
store 43 none 091300
f43=$out
expect "store: none has no .md" '[[ $rc == 0 && $(field "$f43" .md_path) == null && ! -e "${f43%.json}.md" ]]'
store 44 issue.follow-ups 091400
f44=$out
expect "store: issue.follow-ups: the .md is the issue's body, after the PR's follow-up marker" \
	'[[ $(head -n 1 "$(field "$f44" .md_path)") == "<!-- gh-pr-review:follow-ups github.com/o/r#44 -->" &&
		$(sed -n 2p "$(field "$f44" .md_path)") == "- [ ] F1 a.sh:1 x" ]]'
lib 'shepherd_store "$1" "$2" "$3"' "$(prop 45 issue.follow-ups 2026-11-26T09:14:30Z |
	jq '.proposal.issue.body = "Intro\n\n- [ ] **L1** · a.sh:1 — x\n- [ ] **F2** b.sh:2 y"')" 20261126T091430Z 261126T091430
md45=$(field "$out" .md_path)
expect "store: issue.follow-ups: an item that starts with its finding ID is keyed by it" \
	'[[ $(sed -n 4,5p "$md45") == "- [ ] **L1** · a.sh:1 — x <!-- gh-pr-review:item L1 -->"$'"'"'\n'"'"'"- [ ] **F2** b.sh:2 y <!-- gh-pr-review:item F2 -->" ]]'
lib 'shepherd_text issue.follow-ups github.com/o/r#45 r-45-261126T091430 azure-anthropic/claude-opus-5-5-fast "$(cat "$1")"' "$md45"
expect "store: the text of issue.follow-ups is the same once made again (the preview, an edit)" '[[ "$out" == "$(cat "$md45")" ]]'
# PR 45's proposal was only for these checks: the inbox below knows PRs 42 to 44.
rm -rf "$stub/state/github.com/o/r/45"

store 42 comment.nudge 091500
f42b=$out
expect "store: a new proposal makes the PR's older pending one stale" \
	'[[ $(field "$f42" "[.state, .stale_reason] | join(\" \")") == "stale replaced by r-42-261126T091500" ]]'
lib 'shepherd_new_id "My--Repo.x" 7 261126T091500'
expect "id: the repo in lowercase, no --" '[[ $out == my-repo.x-7-261126T091500 ]]'
lib 'printf "%s\n" "<!-- gh-pr-review shepherd id=x -->" "<!-- gh-pr-review:round {} -->" "" "a" "" | shepherd_wrap y m "$(cat)"'
expect "wrap: markers the text holds are dropped, once" \
	'[[ $(grep -c "<!-- gh-pr-review" <<<"$out") == 1 && $(head -n 1 <<<"$out") == a && $(grep -c "id=y" <<<"$out") == 1 ]]'

# ── The inbox ──
shep inbox --json
expect "inbox --json: schema 1, the pending ones, newest first" \
	'[[ $rc == 0 && $(jq -r "[.schema, (.proposals | map(.id) | join(\",\"))] | join(\" \")" <<<"$out") == "1 r-42-261126T091500,r-44-261126T091400,r-43-261126T091300" ]]'
want='["account","action","created_at","id","issue_title","json_path","key","md_path","model","preview","reason","reviewers","revision","risk","state","title","url"]'
expect "inbox --json: each entry's fields" \
	'[[ $(jq -c ".proposals | map(keys) | unique" <<<"$out") == "[$want]" ]]'
expect "inbox --json: key and url of the PR, the account" \
	'[[ $(jq -r ".proposals[0] | [.key, .url, .account.user, .md_path == \"${f42b%.json}.md\"] | join(\" \")" <<<"$out") == "github.com/o/r#42 https://github.com/o/r/pull/42 me true" ]]'
entry() { jq -c --arg id "$1" '.proposals[] | select(.id == $id)' <<<"$out"; }
expect "inbox --json: each one's risk, from the catalog (lib/shepherd.jq)" \
	'[[ $(jq -r "[.proposals[] | \"\\(.action)=\\(.risk)\"] | join(\" \")" <<<"$out") == "comment.nudge=low issue.follow-ups=low none=none" ]]'
md42b=$(field "$f42b" .md_path)
md44=$(field "$f44" .md_path)
expect "inbox --json: a comment's preview: the PR comment, exactly as approve posts it (the .md, marker and footer)" \
	'[[ $(entry r-42-261126T091500 | jq -c ".preview | map(del(.body))") == "[{\"kind\":\"comment\",\"target\":\"github.com/o/r#42\"}]" &&
		"$(entry r-42-261126T091500 | jq -r ".preview[0].body")" == "$(cat "$md42b")" ]]'
expect "inbox --json: follow-ups' preview: the issue (title, body), then the PR comment that links it, the URL a placeholder" \
	'[[ $(entry r-44-261126T091400 | jq -c ".preview | map(del(.body))") == "[{\"kind\":\"issue\",\"target\":\"github.com/o/r\",\"title\":\"Follow-ups for #44\"},{\"kind\":\"comment\",\"target\":\"github.com/o/r#44\"}]" &&
		"$(entry r-44-261126T091400 | jq -r ".preview[0].body")" == "$(cat "$md44")" &&
		"$(entry r-44-261126T091400 | jq -r ".preview[1].body")" == "The findings that can wait are follow-ups: <issue URL>"*"*Drafted by gh pr-review shepherd · Prepared with AI assistance · Claude Opus · approved by a person before posting*"*"<!-- gh-pr-review shepherd id=r-44-261126T091400 -->" ]]'
expect "inbox --json: none's preview: nothing posted" '[[ $(entry r-43-261126T091300 | jq -c .preview) == "[]" ]]'
revs=$(jq -r ".proposals[].revision" <<<"$out")
expect "inbox --json: a revision each, a SHA-256, one per draft" \
	'[[ $(grep -cE "^[0-9a-f]{64}$" <<<"$revs") == 3 && $(sort -u <<<"$revs" | wc -l | tr -d " ") == 3 ]]'
shep inbox --json
expect "inbox --json: the same revision when read again" '[[ $(jq -r ".proposals[].revision" <<<"$out") == "$revs" ]]'
shep inbox
expect "inbox: id, PR, action, reason" \
	'[[ $rc == 0 && $(head -n 2 <<<"$out") == "r-42-261126T091500  o/r#42  comment.nudge"$'"'"'\n'"'"'"    because 42" ]]'
echo "{bad" >"$stub/state/github.com/o/r/42/shepherd/20261126T000000Z-none.json"
shep inbox --json
expect "inbox: a file that is not JSON is left out" '[[ $rc == 0 && $(jq ".proposals | length" <<<"$out") == 3 ]]'

# ── reject ──
shep reject r-44-261126T091400 --reason "not now"
expect "reject: rejected, with the reason" \
	'[[ $rc == 0 && $(field "$f44" "[.state, .rejected_reason] | join(\" \")") == "rejected not now" ]]'
shep inbox --json
expect "reject: out of the inbox" '[[ $(jq -r ".proposals | map(.id) | join(\",\")" <<<"$out") == r-42-261126T091500,r-43-261126T091300 ]]'
shep reject r-44-261126T091400
expect "reject: a rejected one again: refused" '[[ $rc == 1 ]] && grep -q "rejected, not pending" "$stub/err"'
shep reject r-99-261126T091400
expect "reject: an unknown id: refused" '[[ $rc == 1 ]] && grep -q "no proposal r-99" "$stub/err"'
shep reject "../x"
expect "reject: not an id: refused" '[[ $rc == 1 ]] && grep -q "not a proposal id" "$stub/err"'

# ── edit ──
mkdir -p "$stub/bin"
# The editor replaces the text and drops the marker and the footer.
cat >"$stub/edit.sh" <<'E'
#!/usr/bin/env bash
printf 'Edited text\n' >"$1"
E
chmod +x "$stub/edit.sh"
rev42() { shep inbox --json && jq -r '.proposals[] | select(.id == "r-42-261126T091500") | .revision' <<<"$out"; }
rev_before=$(rev42)
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit: the new text, with the footer and the marker again" \
	'[[ $rc == 0 && $(head -n 1 "$md42b") == "Edited text" && $(tail -n 1 "$md42b") == "<!-- gh-pr-review shepherd id=r-42-261126T091500 -->" &&
		$(grep -c "Drafted by gh pr-review shepherd" "$md42b") == 1 && $(field "$f42b" .edited_at) != null ]]'
printf '#!/usr/bin/env bash\n: \n' >"$stub/edit.sh"
before=$(cat "$md42b")
rev_edited=$(rev42)
expect "edit: the draft's revision changes" '[[ -n $rev_edited && $rev_edited != "$rev_before" ]]'
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit (control): no change, nothing written" '[[ $rc == 0 && $out == *"No change"* && $(cat "$md42b") == "$before" ]]'
expect "edit (control): no change, the same revision" '[[ $(rev42) == "$rev_edited" ]]'
printf '#!/usr/bin/env bash\nprintf "\\n<!-- gh-pr-review shepherd id=x -->\\n" >"$1"\n' >"$stub/edit.sh"
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit: an empty text is refused, the proposal unchanged" '[[ $rc == 1 && $(cat "$md42b") == "$before" ]]'
EDITOR="$stub/edit.sh" shep edit r-43-261126T091300
expect "edit: none has no text to edit" '[[ $rc == 1 ]] && grep -q "posts nothing" "$stub/err"'
EDITOR="$stub/edit.sh" shep edit r-44-261126T091400
expect "edit: a rejected one is refused" '[[ $rc == 1 ]] && grep -q "rejected, not pending" "$stub/err"'

# ── Which PRs: the rules (lib/shepherd.jq), on status --json entries ──
cand() { # <label> <who> <roles> [<jq: more fields>]
	jq -nc --arg l "$1" --arg w "$2" --argjson r "$3" "{label: \$l, turn: {who: \$w}, roles: \$r, author: \"bob\",
		flags: [], superseded_by: null, loop_check: null, updated_at: (now - 5 * 86400 | todate)} + (${4:-{\}})"
}
# A function, not a command substitution: Bash 3.2 can't parse a case statement inside $( ).
cands() {
	local i=0 e more
	for e in "churning others reviewed" "nit-loop me reviewer" "converging others author" \
		"ready author reviewed" "ready merge author" "stale others reviewer" \
		"stale others author" "churning others author" "churning others author" \
		"churning others author" "early me author" "ready author reviewed" \
		"early others author" "new others author" "stale others author" "early others author" \
		"in-review others author" "early me author" "in-review others reviewer"; do
		i=$((i + 1))
		# shellcheck disable=SC2086 # the entry's words: label, turn, role
		set -- $e
		case $i in
		3) more='{loop_check: {decision: "stop"}}' ;;
		8) more='{author: "dependabot[bot]"}' ;;
		9) more='{flags: ["ignored"]}' ;;
		10) more='{superseded_by: "github.com/o/r#99"}' ;;
		12) more='{updated_at: (now - 86400 | todate)}' ;;
		# Mine, waiting on others: 15 quiet days, 6, 40 (stale), a draft, 15 (waiting on others); mine but my turn;
		# not mine, waiting on others.
		13) more='{turn: {who: "others", reason: "waiting on a review from alice, carol"}, updated_at: (now - 15 * 86400 | todate)}' ;;
		14) more='{turn: {who: "others", reason: "waiting on a review from alice"}, updated_at: (now - 6 * 86400 | todate)}' ;;
		15) more='{updated_at: (now - 40 * 86400 | todate)}' ;;
		16) more='{draft: true, turn: {who: "others", reason: "draft"}, updated_at: (now - 15 * 86400 | todate)}' ;;
		17) more='{turn: {who: "others", reason: "waiting on others"}, updated_at: (now - 15 * 86400 | todate)}' ;;
		18 | 19) more='{updated_at: (now - 15 * 86400 | todate)}' ;;
		*) more='{}' ;;
		esac
		cand "$1" "$2" "[\"$3\"]" "$more + {key: \"github.com/o/r#$i\", url: \"https://github.com/o/r/pull/$i\"}"
	done | jq -sc '{prs: .}'
}
entries=$(cands)
pick() { jq -r -L "$root/lib" --arg only "${1:-}" 'include "shepherd"; shepherd_candidates(now; $only)
	| map("\(.pr.key | sub(".*#"; "")):\(.why | join("+"))") | join(" ")' <<<"$entries"; }
out=$(pick)
expect "candidates: Churning, Nit loop, a stop, Ready and waiting (not mine), mine waiting on others 7 days; my turn first" \
	'[[ $out == "2:nit loop 1:churning 3:the loop check stops the next round 4:ready, waiting on author 13:waiting on alice, carol for 15 days 17:waiting on others for 15 days" ]]'
expect "candidates (control): no bots, ignored, superseded, Converging, Early; no Ready of mine or updated lately" \
	'[[ " $out " != *" 5:"* && " $out " != *" 7:"* && " $out " != *" 8:"* && " $out " != *" 9:"* && " $out " != *" 10:"* &&
		" $out " != *" 11:"* && " $out " != *" 12:"* ]]'
expect "candidates: no Stale PR, even with my review requested (housekeeping lists it)" '[[ " $out " != *" 6:"* ]]'
expect "candidates: mine waiting on others, not after 6 days, not Stale (40 days), not a draft" \
	'[[ " $out " != *" 14:"* && " $out " != *" 15:"* && " $out " != *" 16:"* ]]'
expect "candidates (control): mine but my turn, or not mine, is not nudged after 15 days" \
	'[[ " $out " != *" 18:"* && " $out " != *" 19:"* ]]'
out=$(jq -r -L "$root/lib" 'include "shepherd"; shepherd_candidates(now; ""; {nudge_after_days: 16})
	| map(.pr.key | sub(".*#"; "")) | join(" ")' <<<"$entries" 2>&1 || true)
expect "candidates: nudge_after_days, 16: not after 15 days" '[[ $out == "2 1 3 4" ]]'
out=$(jq -r -L "$root/lib" 'include "shepherd"; shepherd_candidates(now; ""; {nudge_after_days: 6})
	| map(.pr.key | sub(".*#"; "")) | join(" ")' <<<"$entries" 2>&1 || true)
expect "candidates: nudge_after_days, 6: after 6 days" '[[ $out == "2 1 3 4 13 14 17" ]]'
out=$(pick https://github.com/O/r/pull/1)
expect "candidates: --pr keeps that PR alone, its URL in any case" '[[ $out == "1:churning" ]]'
out=$(jq -r -L "$root/lib" 'include "shepherd"; .prs[0].hold = {note: null, since: null, lane: null}
	| .prs[12].hold = {note: "Q1", since: null, lane: "Storage"}
	| shepherd_candidates(now; "") | map(.pr.key | sub(".*#"; "")) | join(" ")' <<<"$entries")
expect "candidates: none on hold, on its own (#1) or with its lane (#13)" '[[ $out == "2 3 4 17" ]]'
# Housekeeping's groups are the dashboard's :mute-stale's (dash/src/mute_stale.rs): author wins over reviewer.
out=$(jq -c -n -L "$root/lib" --argjson a "$(cand stale others '["author", "reviewer"]' '{key: "k#1"}')" \
	--argjson r "$(cand stale others '["reviewer"]' '{key: "k#2"}')" --argjson m "$(cand stale others '["author"]' '{key: "k#3"}')" \
	'include "shepherd"; {prs: [$a, $r, $m]} | shepherd_housekeeping(now) | map_values(map(.key + ":" + .role))')
expect "housekeeping: a Stale PR that is mine and asks my review is under Yours, as :mute-stale groups it" \
	'[[ $out == "{\"requested\":[\"k#2:reviewer\"],\"mine\":[\"k#1:author\",\"k#3:author\"]}" ]]'
expect "housekeeping (control): my review requested alone under Your review requested, mine alone under Yours" \
	'jq -e "(.requested | index(\"k#2:reviewer\")) and (.mine | index(\"k#3:author\"))" <<<"$out" >/dev/null'
# My PR's nudge goes out as the account that wrote it, whichever account's row status kept (of two whose turn ties,
# the first: here bob, a reviewer). Ready and the loop rules keep the account that listed the PR.
out=$(jq -c -n --argjson p1 "$(cand new others '["author", "reviewed"]' '{author: "me", account: "bob", key: "o/r#1",
		turn: {who: "others", reason: "waiting on a review from alice"}, updated_at: (now - 15 * 86400 | todate)}')" \
	--argjson p2 "$(cand churning others '["reviewed"]' '{account: "bob", key: "o/r#2"}')" \
	--argjson p3 "$(cand ready author '["reviewed"]' '{author: "carol", account: "bob", key: "o/r#3"}')" \
	--argjson p4 "$(cand new others '["author"]' '{author: "me", account: "me", key: "o/r#4", updated_at: (now - 15 * 86400 | todate)}')" \
	--argjson p5 "$(cand new others '["author", "reviewed"]' '{author: "zed", account: "bob", key: "o/r#5",
		updated_at: (now - 15 * 86400 | todate)}')" \
	'{accounts: [{host: "github.com", user: "bob"}, {host: "github.com", user: "me"}], prs: [$p1, $p2, $p3, $p4, $p5]}' |
	jq -r -L "$root/lib" 'include "shepherd"; shepherd_candidates(now; "") | map("\(.pr.key | sub(".*#"; "")):\(.pr.account)")
		| join(" ")')
expect "author account: my PR's nudge, its row bob's (a reviewer), is drafted as me, its author; none with no author account" \
	'[[ $out == "1:me 2:bob 3:bob 4:me" ]]'
expect "author account (control): Churning and Ready keep the account that listed them, as before" \
	'[[ " $out " == *" 2:bob "* && " $out " == *" 3:bob "* && " $out " == *" 4:me"* ]]'

# ── The off switch ──
for cmd in "inbox" "reject r-42-261126T091500" "edit r-42-261126T091500"; do
	# shellcheck disable=SC2086 # the command's words
	GH_PR_REVIEW_SHEPHERD=off shep $cmd
	expect "off: shepherd $cmd refused" '[[ $rc == 1 ]] && grep -q "The shepherd is off" "$stub/err"'
done
expect "off: the proposal unchanged" '[[ $(field "$f42b" .state) == pending ]]'

# ── The stubs: status's gh (tests/lib/status-stub.sh) in $stub/gh, and in $stub/bin a gh in front of it ──
# The front gh answers what the shepherd reads and posts, from status's test data (prs.json): pr view, the REST
# reviews, the review threads; the PR's comments (comments.json) and the repo's issues (issues.json: listed by creator,
# read by number); and the posts,
# logged in posts.log (method, path and the JSON sent) and added to comments.json or issues.json; an issue's edit
# (PATCH) is logged there too, with method PATCH, and replaces its body in issues.json. view.<N>.json is
# merged over PR N's pr view (a state CLOSED), view.<N>.after replaces it after a read; fail.post fails every post,
# fail.reviewers the review requests. Every call is logged in shep.log.
# shellcheck source=/dev/null # tests/lib/status-stub.sh, linted on its own
source "$root/tests/lib/status-stub.sh"
status_stub_init
cat >"$stub/bin/gh" <<S
#!/usr/bin/env bash
stub=$stub
S
cat >>"$stub/bin/gh" <<'S'
echo "$* token=${GH_TOKEN:-none}" >>"$stub/shep.log"
path=""
input=""
prev=""
for a in "$@"; do
	case "$prev" in --input) input=$a ;; esac
	case "$a" in repos/* | graphql) [[ -n "$path" ]] || path=$a ;; esac
	prev=$a
done
case "$*" in
"auth token"* | "auth status"* | *" user --jq"*) exec "$stub/gh" "$@" ;;
"pr view "*)
	[[ ! -e "$stub/fail.view" ]] || exit 1
	over=$stub/view.$3.json
	[[ -e "$over" ]] || over=$stub/empty.json
	jq --arg id "P$3" --slurpfile o "$over" '.[$id] | {state, headRefOid, title, body: (.body // ""), url, updatedAt,
		additions, deletions, changedFiles, author: {login: .author.login},
		reviews: [.reviews.nodes[] | {author: {login: .author.login}, body, submittedAt, state}],
		reviewRequests: [.reviewRequests.nodes[]?.requestedReviewer | if .login then {login} else {name: .slug} end],
		comments: [.comments.nodes[]? | {author: {login: .author.login}, body, createdAt}]} * $o[0]' "$stub/prs.json"
	# view.<N>.after: PR N's view from the next read on.
	[[ ! -e "$stub/view.$3.after" ]] || mv "$stub/view.$3.after" "$stub/view.$3.json"
	;;
*"-X POST"*)
	[[ ! -e "$stub/fail.post" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
	[[ ! -e "$stub/fail.reviewers" || "$path" != */requested_reviewers ]] || { echo "gh: HTTP 422" >&2; exit 1; }
	body=$(if [[ "$input" == - ]]; then cat; else cat "$input"; fi)
	jq -nc --arg p "$path" --argjson b "$body" '{path: $p, body: $b}' >>"$stub/posts.log"
	case "$path" in
	*/issues/*/comments)
		n=$(jq -s 'length' "$stub/posts.log")
		r=$(jq -nc --argjson b "$body" --arg n "$n" --arg p "$path" '{id: ($n | tonumber), body: $b.body,
			created_at: (now | todate), user: {login: "me"},
			html_url: "https://github.com/\($p | split("/")[1:3] | join("/"))/pull/\($p | split("/")[4])#issuecomment-\($n)"}')
		jq -c --argjson r "$r" '. + [$r]' "$stub/comments.json" >"$stub/c.tmp" && mv "$stub/c.tmp" "$stub/comments.json"
		printf '%s\n' "$r" ;;
	*/issues)
		r=$(jq -nc --argjson b "$body" --arg p "$path" '{number: 77, title: $b.title, body: $b.body, user: {login: "me"},
			html_url: "https://github.com/\($p | split("/")[1:3] | join("/"))/issues/77"}')
		jq -c --argjson r "$r" '[$r] + .' "$stub/issues.json" >"$stub/i.tmp" && mv "$stub/i.tmp" "$stub/issues.json"
		printf '%s\n' "$r" ;;
	*) echo '{}' ;;
	esac
	;;
*"--method PATCH"*)
	[[ ! -e "$stub/fail.post" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
	body=$(if [[ "$input" == - ]]; then cat; else cat "$input"; fi)
	jq -nc --arg p "$path" --argjson b "$body" '{method: "PATCH", path: $p, body: $b}' >>"$stub/posts.log"
	n=${path##*/}
	jq -c --argjson n "$n" --argjson b "$body" 'map(if .number == $n then .body = $b.body else . end)' "$stub/issues.json" \
		>"$stub/i.tmp" && mv "$stub/i.tmp" "$stub/issues.json"
	echo '{}'
	;;
*"graphql"*"reviewThreads"*)
	echo '{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":{"body":"The PR.","reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"path":"a.sh","line":3,"originalLine":3,"isResolved":false,"isOutdated":false,"comments":{"totalCount":1,"nodes":[{"author":{"login":"bob"},"body":"Why twice?"}]}}]}}}}}' ;;
*/pulls/*/reviews*)
	n=$(cut -d/ -f5 <<<"$path")
	jq -c --arg id "P$n" '[.[$id].reviews.nodes[] | {id: (.fullDatabaseId | tonumber), body, state,
		commit_id: .commit.oid, submitted_at: .submittedAt, author_association: .authorAssociation,
		user: {login: .author.login, type: "User"}}]' "$stub/prs.json" ;;
*/issues/*/comments*) cat "$stub/comments.json" ;;
*/pulls/*/comments*) echo '[]' ;;
*"/issues?"*)
	# Listed by their creator, as GitHub does.
	creator=$(sed -n 's/.*creator=\([^&]*\).*/\1/p' <<<"$path")
	jq -c --arg c "$creator" '[.[] | select($c == "" or (.user.login // "") == $c)]' "$stub/issues.json" ;;
*/issues/[0-9]*)
	# One issue by its number: fail.issue, a 502; not in issues.json, a 404.
	[[ ! -e "$stub/fail.issue" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
	jq -ec --argjson n "${path##*/}" '.[] | select(.number == $n)' "$stub/issues.json" ||
		{ echo "gh: Not Found (HTTP 404)" >&2; exit 1; } ;;
*/compare/*) echo 1 ;;
*) exec "$stub/gh" "$@" ;;
esac
S
chmod +x "$stub/bin/gh"
# A stub pi that must not run before step 4's tests: it logs its call.
printf '#!/usr/bin/env bash\necho called >>"%s/pi.calls"\n' "$stub" >"$stub/bin/pi"
chmod +x "$stub/bin/pi"
reset() { # the shepherd's state: no proposal, no comment or issue, no post
	rm -rf "$stub/state" "$stub"/view.*.json "$stub"/view.*.after "$stub/fail.post" "$stub/fail.reviewers" "$stub/fail.view" \
		"$stub/fail.issue"
	echo '[]' >"$stub/comments.json"
	echo '[]' >"$stub/issues.json"
	: >"$stub/posts.log"
	: >"$stub/shep.log"
	: >"$stub/pi.calls"
}
# PRs: 1 Churning (blocking 5 6 7), 2 a Nit loop (2 3 3), 3 Converging (6 4 2), 4 stopped by the loop check
# (5 6 7 8), by bob: my review requested. All mine but 4.
setup '[pr(1; {reviews: {nodes: [round(30; 5; "no"), round(20; 6; "no"), round(10; 7; "no")]}}),
	pr(2; {reviews: {nodes: [round(30; 2; "no"), round(20; 3; "no"), round(10; 3; "no")]}}),
	pr(3; {reviews: {nodes: [round(30; 6; "no"), round(20; 4; "no"), round(10; 2; "no")]}}),
	pr(4; bob + {roles: ["reviewer", "reviewed"], reviews: {nodes: [round(40; 5; "no"), round(30; 6; "no"),
		round(20; 7; "no"), round(10; 8; "no")]}})]'
reset
shep --dry-run
expect "dry run: the PRs it would look at, and why; my turn first" \
	'[[ $rc == 0 && $(grep -c "^  github.com/o/r#" <<<"$out") == 3 &&
		$(grep "^  github.com/o/r#" <<<"$out" | sed "s/  (turn.*//") == "  github.com/o/r#1  churning"$'"'"'\n'"'"'"  github.com/o/r#2  nit loop"$'"'"'\n'"'"'"  github.com/o/r#4  churning · the loop check stops the next round" ]]'
expect "dry run: no model call, no proposal, no post" \
	'[[ ! -s "$stub/pi.calls" && ! -s "$stub/posts.log" && -z $(find "$stub/state" -path "*/shepherd/*" 2>/dev/null) ]]'
expect "dry run (control): Converging is not looked at" '[[ $out != *"o/r#3 "* ]]'
expect "dry run: each PR read with the account that listed it" \
	'[[ $(grep -c "^pr view .* token=tok-me$" "$stub/shep.log") == 3 ]]'
config '{"shepherd": {"max_prs_per_run": 1}}'
shep --dry-run
expect "dry run: shepherd.max_prs_per_run" \
	'[[ $rc == 0 && $(grep -c "^  github.com/o/r#" <<<"$out") == 1 && $out == *"… and 2 more"* ]]'
config '{"shepherd": {"max_prs_per_run": "x"}}'
shep --dry-run
expect "config: max_prs_per_run must be a number" '[[ $rc == 1 ]] && grep -q "max_prs_per_run must be a whole number" "$stub/err"'
rm -f "$stub/config/gh-pr-review/config.json"
shep --dry-run --pr https://github.com/o/r/pull/3
expect "--pr: a PR it does not look at, said so" '[[ $rc == 0 && $out == "Nothing for the shepherd on https://github.com/o/r/pull/3:"* ]]'
shep --dry-run --pr https://github.com/o/r/pull/2
expect "--pr: that PR alone" '[[ $rc == 0 && $(grep -c "^  github.com/o/r#" <<<"$out") == 1 && $out == *"o/r#2  nit loop"* ]]'

# ── Change keys: a PR unchanged since its last proposal is skipped ──
key1='{"head": "head1", "rounds": 3, "last_human_review": null, "label": "churning"}'
lib 'shepherd_store "$1" 20261126T091200Z 261126T091200' "$(prop 1 comment.loop-check | jq --argjson k "$key1" '.change_key = $k')"
shep --dry-run
expect "key: PR 1, unchanged since its pending proposal, is skipped" \
	'[[ $out == *"skip github.com/o/r#1: unchanged since its last proposal, r-1-261126T091200 (pending)"* && $out != *"  github.com/o/r#1  "* ]]'
shep reject r-1-261126T091200 --reason no
shep --dry-run
expect "key: and once rejected, still skipped" '[[ $out == *"skip github.com/o/r#1: unchanged since its last proposal, r-1-261126T091200 (rejected)"* ]]'
for change in '.head = "other"' '.rounds = 2' '.last_human_review = "2026-11-26T09:00:00Z"' '.label = "nit-loop"'; do
	reset
	lib 'shepherd_store "$1" 20261126T091200Z 261126T091200' \
		"$(prop 1 comment.loop-check | jq --argjson k "$key1" ".change_key = (\$k | $change)")"
	shep --dry-run
	expect "key: a proposal whose key differs ($change) does not skip the PR" '[[ $out == *"  github.com/o/r#1  churning"* ]]'
done
lib 'shepherd_facts_json "$1" me' '{"state": "OPEN", "headRefOid": "h",
	"author": {"login": "bob"}, "reviews": [{"author": {"login": "me"}, "body": "<!-- gh-pr-review generated -->\nx",
	"submittedAt": "2026-11-20T00:00:00Z"}, {"author": {"login": "ann"}, "body": "ok", "submittedAt": "2026-11-21T00:00:00Z"},
	{"author": {"login": "ci[bot]"}, "body": "", "submittedAt": "2026-11-22T00:00:00Z"},
	{"author": {"login": "eve"}, "body": "<!-- gh-pr-review generated -->\ny", "submittedAt": "2026-11-23T00:00:00Z"},
	{"author": {"login": "me"}, "state": "PENDING", "body": "wip", "submittedAt": null},
	{"author": {"login": "bob"}, "body": "thanks", "submittedAt": "2026-11-19T00:00:00Z"}],
	"reviewRequests": [{"login": "cy"}, {"name": "team"}]}'
expect "facts: the latest human review (no round, outsider's or not; no pending one), who a nudge may re-request" \
	'[[ $out == "{\"state\":\"OPEN\",\"head\":\"h\",\"last_human_review\":\"2026-11-21T00:00:00Z\",\"involved\":[\"ann\",\"cy\",\"eve\"]}" ]]'
reset
GH_PR_REVIEW_SHEPHERD=off shep --dry-run
expect "off: shepherd --dry-run refused, before any call" '[[ $rc == 1 && ! -s "$stub/shep.log" ]] && grep -q "The shepherd is off" "$stub/err"'

# ── The pi call: a stub pi (its reply in $stub/reply), the prompt, the guards, the check of the reply ──
cat >"$stub/bin/pi" <<S
#!/usr/bin/env bash
stub=$stub
S
cat >>"$stub/bin/pi" <<'S'
echo called >>"$stub/pi.calls"
pwd -P >"$stub/pi.pwd"
# Its arguments are its flags; it reads its stdin to EOF, as pi does in print mode: that is the prompt.
printf '%s\n' "$@" >"$stub/pi.flags"
cat >"$stub/pi.prompt"
mkdir -p "$stub/prompts"
cp "$stub/pi.prompt" "$stub/prompts/$(wc -l <"$stub/pi.calls" | tr -d ' ')"
{
	echo "git=$(command -v git)"
	echo "count=${GIT_CONFIG_COUNT:-} prompt=${GIT_TERMINAL_PROMPT:-} ssh=${GIT_SSH_COMMAND:-} askpass=${GIT_ASKPASS:-}"
	git commit -m x 2>&1 | head -n 1
} >"$stub/pi.env"
# What it could reach GitHub with: the token variables, and gh's config folder (its path, mode and entries).
{
	for v in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN; do echo "$v=${!v-unset}"; done
	echo "GH_CONFIG_DIR=$(cd -P "${GH_CONFIG_DIR:-/nonexistent}" 2>/dev/null && pwd -P || echo "${GH_CONFIG_DIR-unset}")"
	[[ -z "${GH_CONFIG_DIR:-}" ]] || ls -ld "$GH_CONFIG_DIR" | cut -c1-10
	[[ -z "${GH_CONFIG_DIR:-}" ]] || ls -A "$GH_CONFIG_DIR" | wc -l | tr -d ' '
} >"$stub/pi.gh"
[[ ! -f "$stub/pi.script" ]] || bash "$stub/pi.script" >>"$stub/pi.env" 2>&1
cat "$stub/reply"
[[ ! -f "$stub/pi.fail" ]] || exit 3
S
chmod +x "$stub/bin/pi"
reply() { # <JSON>: the reply, after some prose, in a json block
	printf 'I read the rounds.\n\n```json\n%s\n```\n' "$1" >"$stub/reply"
}
pi_reset() {
	reset && rm -rf "$stub/pi.script" "$stub/pi.fail" "$stub/pi.pwd" "$stub/pi.flags" "$stub/pi.prompt" "$stub/prompts"
}
proposals() { find "$stub/state" -path '*/shepherd/*.json' ! -path '*/run-*' 2>/dev/null | sort; }
pi_reset
reply '{"action": "comment.loop-check", "reason": "Blocking went 5, 6, 7.", "body": "Blocking findings went **5, 6, 7**. Which of F1 and F2 should we settle first?"}'
shep --pr https://github.com/o/r/pull/1 --model test/model
p1=$(proposals)
expect "pi: one call, one proposal, pending" \
	'[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 1 && -n $p1 && $(field "$p1" .state) == pending && $(field "$p1" .proposal.action) == comment.loop-check ]]'
expect "pi: the proposal says the PR, the account, the model, the key and why" \
	'[[ $(field "$p1" "[.pr.key, .pr.url, .account.host, .account.user, .model, .change_key.head, .change_key.rounds, .change_key.label, (.why | join(\",\"))] | join(\" \")") == "github.com/o/r#1 https://github.com/o/r/pull/1 github.com me test/model head1 3 churning churning" ]]'
expect "pi: the .md is the body, the footer and the marker" \
	'[[ $(head -n 1 "$(field "$p1" .md_path)") == "Blocking findings went **5, 6, 7**. Which of F1 and F2 should we settle first?" && $(tail -n 1 "$(field "$p1" .md_path)") == "<!-- gh-pr-review shepherd id=$(field "$p1" .id) -->" ]]'
expect "pi: printed, with the reason" '[[ $out == *"github.com/o/r#1: comment.loop-check (r-1-"*"): Blocking went 5, 6, 7."* ]]'
expect "pi: the reviewer's flags, and no tools at all: no built-in, extension or MCP tool, no project-local file" \
	'[[ $(tr "\n" " " <"$stub/pi.flags") == "--print --model test/model --no-context-files --no-skills --no-extensions --no-tools --no-mcp --no-approve --thinking high --name pr-shepherd #1 o/r " ]]'
expect "pi: the read-only git first on its PATH, and the git sandbox" \
	'[[ $(sed -n 1p "$stub/pi.env") == git=*/shepherd/run-*/bin/git && $(sed -n 2p "$stub/pi.env") == "count=4 prompt=0 ssh=false askpass=false" &&
		$(sed -n 3p "$stub/pi.env") == "git commit is not allowed in a read-only review" ]]'
expect "pi: no review worktree: it runs in a private folder, removed after" \
	'[[ $(cat "$stub/pi.pwd") == */gh-pr-review-shepherd.*/work && ! -e $(cat "$stub/pi.pwd") ]]'
expect "pi: no GitHub token in its environment (the account's was in the shepherd's)" \
	'[[ $(head -n 4 "$stub/pi.gh" | tr "\n" " ") == "GH_TOKEN=unset GITHUB_TOKEN=unset GH_ENTERPRISE_TOKEN=unset GITHUB_ENTERPRISE_TOKEN=unset " ]] &&
		grep -q "^pr view .* token=tok-me$" "$stub/shep.log"'
expect "pi: gh's config, an empty 0700 folder in the private folder" \
	'[[ $(sed -n 5p "$stub/pi.gh") == "GH_CONFIG_DIR=$(dirname "$(cat "$stub/pi.pwd")")/gh" && $(sed -n 6p "$stub/pi.gh") == drwx------ &&
		$(sed -n 7p "$stub/pi.gh") == 0 ]]'
prompt=$(cat "$stub/pi.prompt")
for want in '"key": "github.com/o/r#1"' 'Why the shepherd looks at it: churning' '"round": 3' 'Loop check for round 4: warn' \
	'## Latest review' '## a.sh:3 · open · bob (1 comments)' '### comment.loop-check' '### issue.follow-ups' \
	'### comment.nudge' '### none' 'Proposals rejected in this state of the PR' 'Exactly one JSON object'; do
	expect "prompt: has $want" '[[ $prompt == *"$want"* ]]'
done
expect "prompt (control): no later action in the catalog" '[[ $prompt != *"review.round"* && $prompt != *"pr.close-superseded"* ]]'
expect "pi: the run folder keeps the prompt, the reply and the context" \
	'run=$(field "$p1" .run_dir) && [[ -f $run/prompt.md && -f $run/reply.md && -f $run/context/rounds.json && -f $run/context/pr-discussion.md && -f $run/context/catalog.json ]]'
expect "pi: nothing posted" '[[ ! -s "$stub/posts.log" ]] && ! grep -q -- "-X POST" "$stub/shep.log"'
# The status cache: the shepherd reads the status, and never writes its cache: none made, and one there left as it is,
# with -u too (one account's result must not replace all of them).
pi_reset
reply '{"action": "none", "reason": "r"}'
shep --dry-run
expect "status cache: a dry run makes none" '[[ $rc == 0 && ! -e "$stub/state/status-cache.json" ]]'
shep --pr https://github.com/o/r/pull/1
expect "status cache: a run makes none" '[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 1 && ! -e "$stub/state/status-cache.json" ]]'
PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json >/dev/null 2>&1 || true
cp "$stub/state/status-cache.json" "$stub/cache.before"
expect "status cache (control): status made one" '[[ -s "$stub/cache.before" ]]'
for args in "--dry-run" "--dry-run -u me" "-u me" ""; do
	rm -rf "$stub/state/github.com"
	# shellcheck disable=SC2086 # the arguments' words
	shep $args
	expect "status cache: shepherd ${args:-(a run)}: the cache byte for byte as it was" \
		'[[ $rc == 0 ]] && cmp -s "$stub/cache.before" "$stub/state/status-cache.json"'
done
rm -f "$stub/cache.before"

# The prompt's size: a long discussion is cut, and the prompt stays within the cap.
pi_reset
jq -n '{body: ("A long description.\n" * 20000)}' >"$stub/view.1.json"
reply '{"action": "none", "reason": "r"}'
shep --pr https://github.com/o/r/pull/1
expect "prompt: a 380 KB description: drafted, the prompt within 200000 bytes, the discussion cut with a note" \
	'[[ $rc == 0 && $(wc -c <"$stub/pi.prompt") -le 200000 && $(wc -c <"$stub/pi.prompt") -gt 150000 ]] &&
		grep -q "^(cut here, after [0-9]* of its [0-9]* bytes: the prompt is at most 200000 bytes)$" "$stub/pi.prompt" &&
		grep -q "^## Discussion$" "$stub/pi.prompt" && grep -q "\"round\": 3" "$stub/pi.prompt"'
expect "prompt: the whole discussion stays in the run's context folder" \
	'[[ $(wc -c <"$(find "$stub/state" -path "*/context/pr-discussion.md")") -gt 380000 ]]'
lib 'printf "%0100d" 0 >"$1/a"; printf "%0900d" 0 >"$1/b"; printf "%0900d" 0 >"$1/c"; shepherd_shares 1000 "$1/a" "$1/b" "$1/c" | tr "\n" " "' "$stub"
expect "shares: an equal part each, what a short input leaves goes to the next ones" '[[ $out == "333 450 450 " ]]'
lib 'shepherd_shares -5 "$1/a" "$1/b" | tr "\n" " "' "$stub"
expect "shares: nothing left, nothing quoted" '[[ $out == "0 0 " ]]'
rm -f "$stub/a" "$stub/b" "$stub/c"

# A long history: three reviews of 50 KiB each. A jq that refuses an argument over 128 KiB, as Linux does
# (MAX_ARG_STRLEN), stands in front of the real one.
mkdir -p "$stub/argmax"
printf '#!/usr/bin/env bash\nfor a in "$@"; do [[ ${#a} -le 131072 ]] || { echo "jq: Argument list too long" >&2; exit 126; }; done\nexec %q "$@"\n' \
	"$(command -v jq)" >"$stub/argmax/jq"
chmod +x "$stub/argmax/jq"
pi_reset
jq -n '{reviews: [range(3) as $i | {author: {login: "ann"}, state: "COMMENTED",
	submittedAt: "2026-11-2\($i)T00:00:00Z", body: ("Review \($i): " + ("x" * 51200))}]}' >"$stub/view.1.json"
reply '{"action": "none", "reason": "r"}'
PATH="$stub/argmax:$PATH" shep --pr https://github.com/o/r/pull/1
expect "long history: three 50 KiB reviews, no argument over 128 KiB: drafted" \
	'[[ $rc == 0 && $(field "$(proposals)" .proposal.action) == none && $(wc -l <"$stub/pi.calls") -eq 1 ]] &&
		! grep -q "Argument list too long" "$stub/err"'
expect "long history: each review quoted, cut at 10000 characters with a note" \
	'[[ $(grep -c "^(cut here, after 10000 of its 51210 characters)$" "$stub/pi.prompt") == 3 &&
		$(grep -c "^## ann · COMMENTED · 2026-11-2[012]T00:00:00Z$" "$stub/pi.prompt") == 3 ]]'
pi_reset
echo '{"reviews": [{"author": {"login": "ann"}, "state": "COMMENTED", "submittedAt": "2026-11-20T00:00:00Z", "body": "Short."}]}' \
	>"$stub/view.1.json"
reply '{"action": "none", "reason": "r"}'
shep --pr https://github.com/o/r/pull/1
expect "long history (control): a short review, quoted whole" \
	'[[ $rc == 0 ]] && grep -qx "Short." "$stub/pi.prompt" && ! grep -q "^(cut here" "$stub/pi.prompt"'

# Several PRs in one run: each pi call reads its own prompt, to EOF, and never the loop's list of PRs.
own_prompts() { # each prompt names one PR
	local f
	for f in "$stub"/prompts/*; do
		[[ $(grep -o "github.com/o/r#[0-9]*" "$f" | sort -u | wc -l) -eq 1 ]] || return 1
	done
}
pi_reset
reply '{"action": "comment.loop-check", "reason": "r", "body": "b"}'
shep --model test/model
expect "several PRs: one call each, one proposal each" \
	'[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 3 && $(proposals | wc -l) -eq 3 && $out == *"3 looked at (0 failed)"* ]]'
expect "several PRs: each prompt is its PR's alone" \
	'own_prompts &&
		[[ $(cat "$stub"/prompts/* | grep -o "^You are the shepherd of a GitHub pull request.s review loop: github.com/o/r#[0-9]*" | sed "s/.*#//" | sort | tr "\n" " ") == "1 2 4 " ]]'

pi_reset
reply '{"action": "comment.loop-check", "reason": "Blocking went 5, 6, 7.", "body": "Blocking findings went **5, 6, 7**. Which of F1 and F2 should we settle first?"}'
shep --pr https://github.com/o/r/pull/1 --model test/model
shep --pr https://github.com/o/r/pull/1 --model test/model
expect "pi: a second run, nothing changed: no call" '[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 1 && $out == *"skip github.com/o/r#1"* ]]'

bad() { # <name> <reply> <error>
	pi_reset
	printf '%s\n' "$2" >"$stub/reply"
	want_err=$3
	shep --pr https://github.com/o/r/pull/1
	expect "check: $1: no proposal, the error printed and kept" \
		'[[ $rc == 1 && -z $(proposals) && $(wc -l <"$stub/pi.calls") -eq 1 ]] && grep -qF -- "$want_err" "$stub/err" &&
			grep -qF -- "$want_err" "$(find "$stub/state" -name error.txt)"'
}
bad "not JSON" 'I think we should wait.' "the reply is not one JSON object"
bad "unknown action" '{"action": "pr.merge", "reason": "r"}' "unknown action: pr.merge"
bad "a later action" '{"action": "review.round", "reason": "r"}' "unknown action: review.round"
bad "no body" '{"action": "comment.loop-check", "reason": "r"}' "comment.loop-check needs a body"
bad "an empty body" '{"action": "comment.nudge", "reason": "r", "body": "  \n "}' "comment.nudge needs a body"
bad "no reason" '{"action": "none"}' "no reason"
bad "an issue without a title" '{"action": "issue.follow-ups", "reason": "r", "issue": {"body": "- [ ] x"}}' \
	"issue.follow-ups needs an issue with a title and a body"
bad "a reviewer not on the PR" '{"action": "comment.nudge", "reason": "r", "body": "b", "reviewers": ["zed"]}' \
	"reviewers not already on the PR: zed"
bad "reviewers on a loop check" '{"action": "comment.loop-check", "reason": "r", "body": "b", "reviewers": ["zed"]}' \
	"comment.loop-check takes no reviewers"
pi_reset
touch "$stub/pi.fail"
reply '{"action": "none", "reason": "r"}'
shep --pr https://github.com/o/r/pull/1
expect "pi fails: no proposal" '[[ $rc == 1 && -z $(proposals) ]] && grep -q "pi failed (3)" "$stub/err"'
pi_reset
reply '{"action": "none", "reason": "Nothing to do."}'
shep --pr https://github.com/o/r/pull/1
expect "check (control): none with a reason is a proposal" '[[ $rc == 0 && $(field "$(proposals)" .proposal.action) == none ]]'
pi_reset
reply '{"action": "comment.nudge", "reason": "r", "body": "Hi @ann, could you look again?", "reviewers": ["ann"], "issue": {"title": "x", "body": "y"}}'
echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
shep --pr https://github.com/o/r/pull/1
expect "check (control): a nudge re-requests a reviewer on the PR; fields it does not take are dropped" \
	'[[ $rc == 0 && $(field "$(proposals)" ".proposal | [.action, (.reviewers | join(\",\")), has(\"issue\")] | join(\" \")") == "comment.nudge ann false" ]]'
lib 'shepherd_rejected "$1" "$2"' "$(dirname "$(dirname "$(proposals)")")" '{"head": "head1", "rounds": 3, "last_human_review": null, "label": "churning"}'
expect "rejected (control): none while pending" '[[ $out == "[]" ]]'
shep reject "$(field "$(proposals)" .id)" --reason "ann is away"
lib 'shepherd_rejected "$1" "$2"' "$(dirname "$(dirname "$(proposals)")")" '{"head": "head1", "rounds": 3, "last_human_review": null, "label": "churning"}'
expect "rejected: the action and reason, under the same key" '[[ $out == "[{\"action\":\"comment.nudge\",\"reason\":\"ann is away\"}]" ]]'
lib 'shepherd_rejected "$1" "$2"' "$(dirname "$(dirname "$(proposals)")")" '{"head": "head2", "rounds": 3, "last_human_review": null, "label": "churning"}'
expect "rejected (control): not under another key" '[[ $out == "[]" ]]'

# ── A PR with a review worktree on this machine: pi still runs in its private folder, with no lock of the clone ──
git_q() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
mkrepo() { # the PR's clone, with a review worktree, named by its pr.json
	rm -rf "$stub/clone" "$stub/clone.reviews"
	git_q init "$stub/clone"
	echo a >"$stub/clone/a.sh"
	git_q -C "$stub/clone" add a.sh
	git_q -C "$stub/clone" commit -m a
	mkdir -p "$stub/clone.reviews/github.com/o/r/b"
	git_q -C "$stub/clone" worktree add --detach "$stub/clone.reviews/github.com/o/r/b/1" HEAD
	mkdir -p "$stub/state/github.com/o/r/1"
	printf '{"clone": "%s", "worktree": "%s"}\n' "$stub/clone" "$stub/clone.reviews/github.com/o/r/b/1" \
		>"$stub/state/github.com/o/r/1/pr.json"
}
pi_reset
mkrepo
reply '{"action": "none", "reason": "Nothing to do."}'
printf '[[ ! -e "%s/clone.reviews/.locks/github.com/o/r/1" ]] && echo no-clone-lock\n' "$stub" >"$stub/pi.script"
echo 'echo changed >>a.sh 2>/dev/null; touch ../escaped' >>"$stub/pi.script"
GH_ENTERPRISE_TOKEN=env-ghe GITHUB_ENTERPRISE_TOKEN=env-ghe2 shep --pr https://github.com/o/r/pull/1
expect "worktree: pi runs in its private folder, not in the review worktree, with no lock of the clone" \
	'[[ $rc == 0 && $(cat "$stub/pi.pwd") == */gh-pr-review-shepherd.*/work && ! -e $(cat "$stub/pi.pwd") ]] &&
		grep -q no-clone-lock "$stub/pi.env" && [[ -z $(git -C "$stub/clone.reviews/github.com/o/r/b/1" status --porcelain) ]]'
expect "worktree: no token variable reaches pi, the enterprise ones of the environment neither" \
	'[[ $(head -n 4 "$stub/pi.gh" | tr "\n" " ") == "GH_TOKEN=unset GITHUB_TOKEN=unset GH_ENTERPRISE_TOKEN=unset GITHUB_ENTERPRISE_TOKEN=unset " ]]'
echo x >"$stub/ext.js"
pi_reset
reply '{"action": "none", "reason": "Nothing to do."}'
GH_PR_REVIEW_PI_EXTENSION="$stub/ext.js" shep --pr https://github.com/o/r/pull/1
expect "pi: GH_PR_REVIEW_PI_EXTENSION is the reviewer's: not loaded by the shepherd" \
	'[[ $rc == 0 ]] && ! grep -q -- "--extension" "$stub/pi.flags" && grep -qx -- --no-tools "$stub/pi.flags"'
lib 'pi_args m "pr-review #1 o/r"; printf "%s " "${PI_ARGS[@]}"'
expect "pi_args (control): the reviewer's flags are unchanged: its tools, no --no-tools" \
	'[[ $out == "--print --model m --no-context-files --no-skills --no-extensions --approve --thinking high --name pr-review #1 o/r " ]]'
GH_PR_REVIEW_PI_EXTENSION="$stub/ext.js" lib 'pi_args m n; printf "%s " "${PI_ARGS[@]}"'
expect "pi_args (control): the reviewer's extension, when it is a file" '[[ $out == *" --name n --extension $stub/ext.js " ]]'
GH_PR_REVIEW_PI_EXTENSION="$stub/ext.js" lib 'pi_args m n --no-tools; printf "%s " "${PI_ARGS[@]}"'
expect "pi_args --no-tools: no tools, no MCP, no project-local file, no extension" \
	'[[ $out == "--print --model m --no-context-files --no-skills --no-extensions --no-tools --no-mcp --no-approve --thinking high --name n " ]]'
# A review of the PR running (its lock held): skipped before anything, whether or not its pr.json names a worktree.
for with in "a review worktree" "no pr.json"; do
	pi_reset
	if [[ $with == "a review worktree" ]]; then mkrepo; else mkdir -p "$stub/state/github.com/o/r/1"; fi
	mkdir "$stub/state/github.com/o/r/1/lock"
	sleep 600 &
	held=$!
	echo "$held" >"$stub/state/github.com/o/r/1/lock/pid"
	shep --pr https://github.com/o/r/pull/1
	expect "running review ($with): skipped, before any read of the PR; no pi call, no proposal, the lock left" \
		'[[ $rc == 0 && ! -s "$stub/pi.calls" && -z $(proposals) &&
			$(grep -c "^pr view" "$stub/shep.log") == 0 &&
			$out == *"skip github.com/o/r#1: a review of it is running"* && $out == *"1 with a review running"* &&
			$(cat "$stub/state/github.com/o/r/1/lock/pid") == "$held" ]]'
	shep --dry-run --pr https://github.com/o/r/pull/1
	expect "running review ($with): dry run, skipped too" \
		'[[ $rc == 0 && $out == *"skip github.com/o/r#1: a review of it is running"* && $out == *"0 to look at"* ]]'
	kill "$held" 2>/dev/null || true
	wait "$held" 2>/dev/null || true
done
pi_reset
mkdir -p "$stub/state/github.com/o/r/1/lock"
echo 999999 >"$stub/state/github.com/o/r/1/lock/pid"
reply '{"action": "none", "reason": "Nothing to do."}'
shep --pr https://github.com/o/r/pull/1
expect "running review (control): a lock whose run is gone: drafted" '[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 1 ]]'

# ── approve: the executor, with a stub gh ──
seq=10
mkp() { # <action> [<jq on the proposal>]: a pending proposal for PR 1 whose key is the PR's now; pf its file, pid its id
	seq=$((seq + 1))
	lib 'shepherd_store "$1" "$2" "$3"' "$(prop 1 "$1" "2026-11-26T09:12:${seq}Z" | jq ".change_key.rounds = 3 | ${2:-.}")" \
		"20261126T0912${seq}Z" "261126T0912$seq"
	pf=$out
	pid=$(field "$pf" .id)
}
posts() { jq -s length "$stub/posts.log"; }
comment_at() { # <id> <days ago> [<login>]: a shepherd comment on PR 1, by <login> (default me)
	jq -c --arg m "<!-- gh-pr-review shepherd id=$1 -->" --argjson d "$2" --arg u "${3:-me}" '. + [{id: 900, body: "x\n\($m)",
		created_at: (now - $d * 86400 | todate), user: {login: $u}, html_url: "https://github.com/o/r/pull/1#issuecomment-900"}]' \
		"$stub/comments.json" >"$stub/c" && mv "$stub/c" "$stub/comments.json"
}
pi_reset
mkp comment.loop-check
shep approve "$pid" </dev/null
expect "approve: asks first; without a terminal and -y, refused, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] && grep -q "pass -y" "$stub/err"'
shep approve "$pid" -y
expect "approve: shows the target and the exact text" \
	'[[ $out == *"Proposal $pid: comment.loop-check on github.com/o/r#1"* && $out == *"posts   a comment on the PR"* && $out == *"<!-- gh-pr-review shepherd id=$pid -->"* ]]'
expect "approve: one comment on the PR, the .md's text exactly" \
	'[[ $rc == 0 && $(posts) == 1 && $(jq -r .path "$stub/posts.log") == repos/o/r/issues/1/comments && "$(jq -r .body.body "$stub/posts.log")" == "$(cat "$(field "$pf" .md_path)")" ]]'
expect "approve: posted as the account that listed the PR" '[[ $(grep -c -- "-X POST .* token=tok-me$" "$stub/shep.log") == 1 ]]'
expect "approve: confirms with the comment's URL, nothing on stderr" \
	'[[ $(tail -n 1 <<<"$out") == "Applied $pid: https://github.com/o/r/pull/1#issuecomment-1" && ! -s "$stub/err" ]]'
expect "approve: applied, with the comment's URL" \
	'[[ $(field "$pf" "[.state, .result.comment_url] | join(\" \")") == "applied https://github.com/o/r/pull/1#issuecomment-1" ]]'
expect "approve: logged in shepherd-log.jsonl, 0600" \
	'[[ $(jq -r "[.id, .action, .account.user, .result.comment_url] | join(\" \")" "$stub/state/shepherd-log.jsonl") == "$pid comment.loop-check me https://github.com/o/r/pull/1#issuecomment-1" && $(perms "$stub/state/shepherd-log.jsonl") == "-rw-------" ]]'
shep approve "$pid" -y
expect "approve: again: already applied, nothing posted" '[[ $rc == 0 && $(posts) == 1 && $out == "Already applied: $pid"* ]]'
shep inbox --json
expect "approve: out of the inbox" '[[ $(jq ".proposals | length" <<<"$out") == 0 ]]'

# Idempotent: the marker is on the PR already (an approve that stopped after its post).
pi_reset
mkp comment.loop-check
comment_at "$pid" 0
shep approve "$pid" -y
expect "idempotent: says so, nothing on stderr" \
	'[[ $(tail -n 1 <<<"$out") == "Applied $pid: https://github.com/o/r/pull/1#issuecomment-900 (already on the PR: not posted again)" && ! -s "$stub/err" ]]'
expect "idempotent: the marker on the PR: not posted again, applied" \
	'[[ $rc == 0 && $(posts) == 0 && $(field "$pf" "[.state, .result.posted, .result.comment_url] | join(\" \")") == "applied false https://github.com/o/r/pull/1#issuecomment-900" ]]'

pi_reset
mkp comment.loop-check
comment_at "$pid" 4 eve
shep approve "$pid" -y
expect "idempotent: the marker in another account's comment: not taken as posted; posted" \
	'[[ $rc == 0 && $(posts) == 1 && $(field "$pf" "[.state, .result.posted] | join(\" \")") == "applied true" ]]'

# The interval between shepherd comments.
pi_reset
mkp comment.nudge
comment_at r-1-other 1
shep approve "$pid" -y
expect "min days: a shepherd comment 1 day ago: refused, still pending, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] && grep -q "less than 3 days ago" "$stub/err"'
config '{"shepherd": {"min_days_between_comments": 0}}'
shep approve "$pid" -y
expect "min days (control): 0 days: posted" '[[ $rc == 0 && $(posts) == 1 ]]'
rm -f "$stub/config/gh-pr-review/config.json"
pi_reset
mkp comment.nudge
comment_at r-1-other 4
shep approve "$pid" -y
expect "min days (control): one 4 days ago: posted" '[[ $rc == 0 && $(posts) == 1 ]]'

# Stale: the PR changed, or closed, since the proposal.
pi_reset
mkp comment.loop-check
echo '{"headRefOid": "pushed"}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "stale: a push since: nothing posted, stale, says to run again" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == stale ]] && grep -q "run gh pr-review shepherd --pr https://github.com/o/r/pull/1 again" "$stub/err"'
shep approve "$pid" -y
expect "stale: approve again: refused" '[[ $rc == 1 && $(posts) == 0 ]] && grep -q "stale, not pending" "$stub/err"'
pi_reset
mkp comment.loop-check
echo '{"state": "CLOSED"}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "closed meanwhile: nothing posted, stale" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" "[.state, .stale_reason] | join(\" \")") == "stale the PR is closed" ]]'
pi_reset
mkp comment.loop-check '.change_key.last_human_review = "2026-11-20T00:00:00Z"'
shep approve "$pid" -y
expect "stale: the latest human review differs: nothing posted" '[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == stale ]]'

# The number of rounds: the trusted rounds, as rounds and status count them (lib/rounds.sh), when drafted and when
# approved. PR 1 gets an ordinary review by ann, a generated one by an outsider (eve), and a pending generated one.
cp "$stub/prs.json" "$stub/prs.orig"
add_reviews() { # <jq: review nodes to add to PR 1>
	jq "def node(\$id; \$l; \$a; \$s; \$at; \$b): {fullDatabaseId: \"\(\$id)\", state: \$s, submittedAt: \$at,
		authorAssociation: \$a, body: \$b, commit: {oid: \"head1\"}, author: {__typename: \"User\", login: \$l}};
		.P1.reviews.nodes += [$1]" "$stub/prs.json" >"$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
}
gen='"<!-- gh-pr-review generated -->\nnot a round"'
add_reviews "node(901; \"ann\"; \"MEMBER\"; \"COMMENTED\"; \"2026-11-20T00:00:00Z\"; \"Looks fine.\"),
	node(902; \"eve\"; \"NONE\"; \"COMMENTED\"; \"2026-11-21T00:00:00Z\"; $gen), node(903; \"me\"; \"MEMBER\"; \"PENDING\"; null; $gen)"
pi_reset
reply '{"action": "comment.loop-check", "reason": "r", "body": "Blocking went 5, 6, 7."}'
shep --pr https://github.com/o/r/pull/1
pf=$(proposals)
status_rounds=$(PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json 2>/dev/null |
	jq '.prs[] | select(.key == "github.com/o/r#1") | .rounds | length')
expect "rounds: drafted with the trusted rounds' number, the one status counts (no outsider's, no pending one)" \
	'[[ $rc == 0 && $(field "$pf" .change_key.rounds) == 3 && $status_rounds == 3 ]]'
# ann's review edited to quote the marker: no round is added, and the latest human review did not move.
jq '.P1.reviews.nodes |= map(if .author.login == "ann" then .body = "> <!-- gh-pr-review generated -->\nI disagree." else . end)' \
	"$stub/prs.json" >"$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
shep approve "$(field "$pf" .id)" -y
expect "rounds: a review that quotes the marker, an outsider's and a pending one: the same key at approve, posted" \
	'[[ $rc == 0 && $(posts) == 1 && $(field "$pf" .state) == applied ]]'
pi_reset
shep --pr https://github.com/o/r/pull/1
pf=$(proposals)
add_reviews "node(904; \"me\"; \"MEMBER\"; \"COMMENTED\"; \"2026-11-22T00:00:00Z\"; \"<!-- gh-pr-review generated -->\nround 4\")"
shep approve "$(field "$pf" .id)" -y
expect "rounds (control): a trusted round since: stale, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == stale ]]'
cp "$stub/prs.orig" "$stub/prs.json"

# The label, recomputed at approve by status's rules: a Stale PR that gets a comment (its update time moves; its head,
# rounds and reviews do not) is Stale no more.
pi_reset
mkp comment.nudge '.change_key.label = "stale"'
shep approve "$pid" -y
expect "label: a Stale PR commented on since: the nudge is stale, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == stale && $(field "$pf" .stale_reason) == *"label stale → churning"* ]]'
pi_reset
mkp comment.nudge '.change_key.label = "stale"'
jq -n '{updatedAt: (now - 40 * 86400 | todate)}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "label (control): still no update for 40 days, still Stale: posted" '[[ $rc == 0 && $(posts) == 1 ]]'
pi_reset
reply '{"action": "none", "reason": "r"}'
jq -n '{updatedAt: (now - 40 * 86400 | todate)}' >"$stub/view.1.json"
shep --pr https://github.com/o/r/pull/1
expect "label: Stale by status's rules at the fresh read (no update for 40 days): skipped, no model call, no proposal" \
	'[[ $rc == 0 && ! -s "$stub/pi.calls" && -z $(proposals) && $out == *"skip github.com/o/r#1: Stale now"* &&
		$out == *"1 skipped: changed since the scan"* ]]'
pi_reset
reply '{"action": "none", "reason": "r"}'
shep --pr https://github.com/o/r/pull/1
expect "label (control): not Stale at the fresh read: drafted" \
	'[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 1 && $(field "$(proposals)" .change_key.label) == churning ]]'

# The account, the off switch, a running review.
pi_reset
mkp comment.loop-check '.account.user = "alice"'
shep approve "$pid" -y
expect "wrong account: gh runs as me, not alice: refused, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] && grep -q "gh runs as me on github.com, not as alice" "$stub/err"'
pi_reset
mkp comment.loop-check
GH_PR_REVIEW_SHEPHERD=off shep approve "$pid" -y
expect "off: approve refused, no gh call" '[[ $rc == 1 && ! -s "$stub/shep.log" && $(field "$pf" .state) == pending ]]'
mkdir "$stub/state/github.com/o/r/1/lock"
sleep 600 &
held=$!
echo "$held" >"$stub/state/github.com/o/r/1/lock/pid"
shep approve "$pid" -y
expect "a review of the PR running: refused, nothing posted" '[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]]'
kill "$held" 2>/dev/null || true
wait "$held" 2>/dev/null || true

# A nudge: the comment, then the reviewers re-requested, only those already on the PR.
pi_reset
mkp comment.nudge '.proposal.reviewers = ["ann"]'
echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "nudge: the comment, then ann re-requested" \
	'[[ $rc == 0 && $(posts) == 2 && $(jq -sr "map(.path) | join(\" \")" "$stub/posts.log") == "repos/o/r/issues/1/comments repos/o/r/pulls/1/requested_reviewers" && $(jq -sc ".[1].body" "$stub/posts.log") == "{\"reviewers\":[\"ann\"]}" ]]'
expect "nudge: shown first" '[[ $out == *"re-requests a review from ann"* ]]'
pi_reset
mkp comment.nudge '.proposal.reviewers = ["ann"]'
shep approve "$pid" -y
expect "nudge: ann no longer on the PR: refused, nothing posted" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] && grep -q "only reviewers already on the PR; not ann" "$stub/err"'

# A nudge half-applied: the comment posted, the review request failed. A retry posts no second comment (and so waits for
# no interval), and checks the reviewers again.
nudge_half() { # a nudge for ann, approved while the review requests fail
	pi_reset
	mkp comment.nudge '.proposal.reviewers = ["ann"]'
	echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
	touch "$stub/fail.reviewers"
	shep approve "$pid" -y
	rm -f "$stub/fail.reviewers"
}
nudge_half
expect "half a nudge: the comment posted, the request failed: still pending, its comment kept" \
	'[[ $rc == 1 && $(posts) == 1 && $(field "$pf" "[.state, .result.comment_url] | join(\" \")") == "pending https://github.com/o/r/pull/1#issuecomment-1" ]]'
echo '{}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "half a nudge: ann removed since, without a review: the retry requests nobody, still pending" \
	'[[ $rc == 1 && $(posts) == 1 && $(field "$pf" .state) == pending ]] && grep -q "not ann" "$stub/err"'
echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
shep approve "$pid" -y
expect "half a nudge (control): ann still requested: the retry requests her, no second comment, no interval refused" \
	'[[ $rc == 0 && $(posts) == 2 && $(jq -sr ".[1].path" "$stub/posts.log") == repos/o/r/pulls/1/requested_reviewers &&
		$(field "$pf" "[.state, .result.posted, .result.reviewers_requested] | join(\" \")") == "applied false true" ]]'
nudge_half
comment_at r-1-other 1
shep approve "$pid" -y
expect "half a nudge: another shepherd comment since: the interval holds for comments, not for this request" \
	'[[ $rc == 0 && $(posts) == 2 && $(field "$pf" .state) == applied ]]'
pi_reset
mkp comment.nudge '.proposal.reviewers = ["ann"]'
echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
echo '{"reviewRequests": []}' >"$stub/view.1.after"
shep approve "$pid" -y
expect "nudge: ann removed between the first read and the request: the PR read again, nobody requested" \
	'[[ $rc == 1 && $(posts) == 1 && $(jq -r .path "$stub/posts.log") == repos/o/r/issues/1/comments && $(field "$pf" .state) == pending ]] &&
		grep -q "not ann" "$stub/err"'

# Follow-ups: the issue, then the comment that links it; never twice.
pi_reset
mkp issue.follow-ups
shep approve "$pid" -y
expect "follow-ups: an issue in the PR's repo, with the marker, then a comment that links it" \
	'[[ $rc == 0 && $(posts) == 2 && $(jq -sr "map(.path) | join(\" \")" "$stub/posts.log") == "repos/o/r/issues repos/o/r/issues/1/comments" &&
		$(jq -sr ".[0].body.title" "$stub/posts.log") == "Follow-ups for #1" &&
		$(jq -sr ".[0].body.body" "$stub/posts.log") == *"<!-- gh-pr-review shepherd id=$pid -->" &&
		$(jq -sr ".[1].body.body" "$stub/posts.log") == "The findings that can wait are follow-ups: https://github.com/o/r/issues/77"*"<!-- gh-pr-review shepherd id=$pid -->" ]]'
expect "follow-ups: confirms with both URLs, nothing on stderr" \
	'[[ $(tail -n 1 <<<"$out") == "Applied $pid: https://github.com/o/r/issues/77 https://github.com/o/r/pull/1#issuecomment-2" && ! -s "$stub/err" ]]'
expect "follow-ups: applied, with both URLs" \
	'[[ $(field "$pf" "[.state, .result.issue_url, .result.comment_url] | join(\" \")") == "applied https://github.com/o/r/issues/77 https://github.com/o/r/pull/1#issuecomment-2" ]]'
pi_reset
mkp issue.follow-ups
jq -nc --arg m "<!-- gh-pr-review shepherd id=$pid -->" '[{number: 70, title: "Follow-ups for #1", body: "x\n\($m)", user: {login: "me"},
	html_url: "https://github.com/o/r/issues/70"}]' >"$stub/issues.json"
shep approve "$pid" -y
expect "follow-ups: the issue is there already: not opened again; the comment links it" \
	'[[ $rc == 0 && $(posts) == 1 && $(jq -r .path "$stub/posts.log") == repos/o/r/issues/1/comments && $(field "$pf" .result.issue_url) == https://github.com/o/r/issues/70 ]]'
pi_reset
mkp issue.follow-ups
jq -nc --arg m "<!-- gh-pr-review shepherd id=other -->" '[{number: 70, title: "Follow-ups for #1", body: "x\n\($m)", user: {login: "me"},
	html_url: "https://github.com/o/r/issues/70"}]' >"$stub/issues.json"
shep approve "$pid" -y
expect "follow-ups (control): an issue with the title but another marker: a new one" '[[ $rc == 0 && $(posts) == 2 ]]'
# The PR has a follow-up issue (a review's post opened it, lib/followups.sh): the preview says a new issue, so approve
# posts nothing rather than edit another one, and says why. Here alice opened it, and PR 1's trusted rounds name it:
# it is read by its number (listing finds only this account's issues).
fu_rounds() { # <number>: PR 1's rounds name follow-up issue <number> in their markers
	jq --argjson n "$1" '.P1.reviews.nodes |= map(if .author.login == "me" and (.body | test("<!-- gh-pr-review:round "))
		then .body |= (split("\n") | .[1] |= (sub("^<!-- gh-pr-review:round "; "") | sub(" -->$"; "") | fromjson
			| .follow_up = {number: $n, url: "https://github.com/o/r/issues/\($n)"}
			| "<!-- gh-pr-review:round " + tojson + " -->") | join("\n"))
		else . end)' "$stub/prs.json" >"$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
}
alice80() {
	jq -nc '[{number: 80, title: "Follow-ups from the review of #1: PR 1", user: {login: "alice"}, state: "open",
		body: "<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\nIntro\n\n- [ ] **L1** · `a.sh:1` — x <!-- gh-pr-review:item L1 sum=1 -->",
		html_url: "https://github.com/o/r/issues/80"}]' >"$stub/issues.json"
}
cp "$stub/prs.json" "$stub/prs.orig"
fu_rounds 80
pi_reset
mkp issue.follow-ups '.proposal.issue.body = "- [ ] **L1** · a.sh:1 — x\n- [ ] **F2** · b.sh:2 — y"'
alice80
shep approve "$pid" -y
expect "follow-ups: the PR's rounds name alice's follow-up issue: nothing posted or edited, still pending, the reason given" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] &&
		grep -q "has a follow-up issue now, https://github.com/o/r/issues/80" "$stub/err" && grep -q "repos/o/r/issues/80 " "$stub/shep.log"'
pi_reset
mkp issue.follow-ups
alice80
touch "$stub/fail.issue"
shep approve "$pid" -y
expect "follow-ups: the issue the rounds name can't be read (502): nothing posted, still pending" \
	'[[ $rc == 1 && $(posts) == 0 && $(field "$pf" .state) == pending ]] && grep -q "could not read the follow-up issue #80" "$stub/err"'
cp "$stub/prs.orig" "$stub/prs.json"
pi_reset
mkp issue.follow-ups
alice80
shep approve "$pid" -y
expect "follow-ups (control): no round names alice's issue, and listing finds only this account's: a new one" \
	'[[ $rc == 0 && $(jq -sr "map(.path) | join(\" \")" "$stub/posts.log") == "repos/o/r/issues repos/o/r/issues/1/comments" ]]'
pi_reset
mkp issue.follow-ups
jq -nc '[{number: 81, title: "x", user: {login: "me"}, state: "open",
	body: "<!-- gh-pr-review:follow-ups github.com/o/r#2 -->", html_url: "https://github.com/o/r/issues/81"}]' >"$stub/issues.json"
shep approve "$pid" -y
expect "follow-ups (control): another PR's follow-up issue is not this one's: a new one" \
	'[[ $rc == 0 && $(jq -sr "map(.path) | join(\" \")" "$stub/posts.log") == "repos/o/r/issues repos/o/r/issues/1/comments" ]]'
pi_reset
mkp issue.follow-ups
touch "$stub/fail.post"
shep approve "$pid" -y
expect "follow-ups: a failed post: nothing applied, still pending" '[[ $rc == 1 && $(field "$pf" .state) == pending ]]'

# What approve posts is the inbox's preview, exactly; --revision binds it to the preview that was shown.
prev() { # <id>: the draft's preview and revision in inbox --json: pv, rev
	shep inbox --json
	pv=$(jq -c --arg id "$1" '.proposals[] | select(.id == $id) | .preview' <<<"$out")
	rev=$(jq -r --arg id "$1" '.proposals[] | select(.id == $id) | .revision' <<<"$out")
}
pi_reset
mkp comment.loop-check
prev "$pid"
shep approve "$pid" --revision "$rev" -y
expect "preview: loop-check: the revision shown: the comment posted is the preview's" \
	'[[ $rc == 0 && $(posts) == 1 && $(jq -r .path "$stub/posts.log") == repos/o/r/issues/1/comments &&
		"$(jq -r .body.body "$stub/posts.log")" == "$(jq -r ".[0].body" <<<"$pv")" ]]'
pi_reset
mkp comment.nudge '.proposal.reviewers = ["ann"]'
echo '{"reviewRequests": [{"login": "ann"}]}' >"$stub/view.1.json"
prev "$pid"
shep approve "$pid" --revision "$rev" -y
expect "preview: nudge: the comment, then the review request, as previewed" \
	'[[ $rc == 0 && $(posts) == 2 && $(jq -r ".[1] | [.kind, .target] | join(\" \")" <<<"$pv") == "review-request github.com/o/r#1" &&
		"$(jq -sr ".[0].body.body" "$stub/posts.log")" == "$(jq -r ".[0].body" <<<"$pv")" &&
		$(jq -sc ".[1].body.reviewers" "$stub/posts.log") == "$(jq -c ".[1].reviewers" <<<"$pv")" ]]'
pi_reset
mkp issue.follow-ups
# A draft saved before the upgrade can still contain the old footer. Preview and approve must both replace it.
draft_md=$(field "$pf" .md_path)
{
	printf '%s\n\n---\n' '- [ ] F1 a.sh:1 x'
	printf '%s\n' '*Drafted by gh pr-review shepherd · model: azure-anthropic/claude-opus-5-5-fast · approved by a person before posting*'
} >"$draft_md"
prev "$pid"
shep approve "$pid" --revision "$rev" -y
expect "preview: follow-ups: the issue's title and body, then the comment, its placeholder the new issue's URL" \
	'[[ $rc == 0 && $(posts) == 2 && "$(jq -sr ".[0].body.title" "$stub/posts.log")" == "$(jq -r ".[0].title" <<<"$pv")" &&
		"$(jq -sr ".[0].body.body" "$stub/posts.log")" == "$(jq -r ".[0].body" <<<"$pv")" &&
		"$(jq -sr ".[1].body.body" "$stub/posts.log")" == "$(jq -r ".[1].body | split(\"<issue URL>\") | join(\"https://github.com/o/r/issues/77\")" <<<"$pv")" ]]'
expect "attribution: both follow-up bodies show Claude Opus, with the exact ID only in the local proposal" \
	'jq -es "length == 2 and all(.[]; .body.body | contains(\"Prepared with AI assistance · Claude Opus\") and (contains(\"claude-opus-5-5-fast\") | not))" "$stub/posts.log" >/dev/null &&
		[[ $(field "$pf" .model) == azure-anthropic/claude-opus-5-5-fast ]]'
pi_reset
mkp comment.loop-check
prev "$pid"
printf '#!/usr/bin/env bash\nprintf "Changed text\\n" >"$1"\n' >"$stub/edit.sh"
EDITOR="$stub/edit.sh" shep edit "$pid"
# The PR moved too: a check after the revision's would make the draft stale.
echo '{"headRefOid": "pushed"}' >"$stub/view.1.json"
: >"$stub/shep.log"
shep approve "$pid" --revision "$rev" -y
expect "revision: the draft edited since it was shown: exit 7, says so, nothing posted, no GitHub call" \
	'[[ $rc == 7 && $(posts) == 0 && ! -s "$stub/shep.log" ]] && grep -q "Not posted: the draft changed since it was shown" "$stub/err"'
expect "revision: refused before any write: still pending, not made stale" '[[ $(field "$pf" .state) == pending ]]'
rm -f "$stub/view.1.json"
prev "$pid"
shep approve "$pid" --revision "$rev" -y
expect "revision (control): the edited draft's revision: the edited text posted" \
	'[[ $rc == 0 && $(posts) == 1 && "$(jq -r .body.body "$stub/posts.log")" == "Changed text"* ]]'
pi_reset
mkp comment.loop-check
shep approve "$pid" --revision 0123abcd -y
expect "revision: another one: exit 7, nothing posted, still pending" '[[ $rc == 7 && $(posts) == 0 && $(field "$pf" .state) == pending ]]'
shep approve "$pid" -y --revision
expect "revision: needs a value" '[[ $rc == 1 && $(posts) == 0 ]] && grep -q -- "--revision requires" "$stub/err"'
EDITOR="$stub/edit.sh" shep edit "$pid"
shep approve "$pid" -y
expect "revision (control): without --revision, the text now is posted, as before" \
	'[[ $rc == 0 && $(posts) == 1 && "$(jq -r .body.body "$stub/posts.log")" == "Changed text"* ]]'

# none: the policy applies it at once, nothing posted.
pi_reset
reply '{"action": "none", "reason": "Waiting on CI."}'
shep --pr https://github.com/o/r/pull/1
expect "policy: none is applied at once: nothing posted, logged, not in the inbox" \
	'[[ $rc == 0 && $(posts) == 0 && $(field "$(proposals)" .state) == applied && $(jq -r .action "$stub/state/shepherd-log.jsonl") == none ]]'
shep inbox --json
expect "policy (control): the inbox is empty" '[[ $(jq ".proposals | length" <<<"$out") == 0 ]]'
expect "hard limits: no merge, close, dismiss, approve or edit call in any run" \
	'! grep -Eq -- "-X (PATCH|PUT|DELETE)|pr (merge|close|review|edit)|/merge|dismissals|event.*APPROVE" "$stub/shep.log"'

# ── Mine, waiting on others; Stale PRs: housekeeping, not candidates ──
# 11 mine, waiting on alice for 15 days; 12 the same, 6 days; 13 a draft, 15 days; 14 mine, Stale (40 days); 15 bob's,
# my review requested, Stale (300 days); 16 bob's, Ready after my round, 4 days quiet.
wait_prs='pr(11; {updatedAt: ago(15 * 24), reviewRequests: {nodes: [{requestedReviewer: {login: "alice"}}]}}),
	pr(12; {updatedAt: ago(6 * 24), reviewRequests: {nodes: [{requestedReviewer: {login: "alice"}}]}}),
	pr(13; {updatedAt: ago(15 * 24), isDraft: true, reviewRequests: {nodes: [{requestedReviewer: {login: "alice"}}]}}),
	pr(14; {updatedAt: ago(40 * 24)}),
	pr(15; bob + {roles: ["reviewer"], updatedAt: ago(300 * 24)}),
	pr(16; bob + {roles: ["reviewed"], updatedAt: ago(4 * 24), reviews: {nodes: [round(96; 0; "yes")]}})'
setup "[$wait_prs]"
pi_reset
shep --dry-run
dry=$out
expect "waiting: mine, waiting on alice for 15 days, looked at" \
	'[[ $rc == 0 && $dry == *"  github.com/o/r#11  waiting on alice for 15 days  (turn: others)"* ]]'
# The PRs a dry run would look at: its lines, not the housekeeping's.
looks() { grep "^  github.com/" <<<"$1" || true; }
expect "waiting: not after 6 days, not a draft, not Stale (40 days)" \
	'[[ $(looks "$dry") != *"o/r#12  "* && $(looks "$dry") != *"o/r#13  "* && $(looks "$dry") != *"o/r#14  "* ]]'
expect "waiting: a Stale PR with my review requested is not looked at" '[[ $(looks "$dry") != *"o/r#15  "* ]]'
expect "waiting (control): Ready and waiting, 3 days, as before" '[[ $dry == *"  github.com/o/r#16  ready, waiting on others  (turn: others)"* ]]'
expect "waiting (control): a dry run writes nothing, calls no model" \
	'[[ ! -s "$stub/pi.calls" && ! -s "$stub/posts.log" && ! -e "$stub/state" ]]'
hk() { sed -n '/^Housekeeping: /,$p' <<<"$1"; }
want_hk="Housekeeping: 2 Stale PRs (no update for over 30 days), nothing drafted for them:
  Your review requested (1):
    github.com/o/r#15  300 days  reviewer
  Yours (1):
    github.com/o/r#14  40 days  author
  Mute them from the dashboard (:mute-stale), or add them to the config's ignore list."
expect "housekeeping: a dry run ends with the Stale PRs, my review requested then mine: key, days, role" \
	'[[ "$(hk "$dry")" == "$want_hk" && $dry == *"proposal."$'"'"'\n\n'"'"'"Housekeeping: "* ]]'
shep --dry-run --pr https://github.com/o/r/pull/11
expect "housekeeping: not with --pr" '[[ $rc == 0 && $out == *"o/r#11  waiting on alice"* && $out != *Housekeeping* ]]'
# A run: the model's reply none (applied, nothing posted); the same section after its summary.
reply '{"action": "none", "reason": "Nothing yet."}'
shep
expect "housekeeping: a run ends with it too, after its summary" \
	'[[ $rc == 0 && $(wc -l <"$stub/pi.calls") -eq 2 && "$(hk "$out")" == "$want_hk" && $out == *"inbox lists the proposals."$'"'"'\n\n'"'"'"Housekeeping: "* ]]'
expect "housekeeping: no proposal for a Stale PR, nothing posted" \
	'[[ -z $(find "$stub/state" -path "*/1[45]/shepherd/*" 2>/dev/null) && ! -s "$stub/posts.log" ]]'
# A reply on 11 since the status was read (its fresh read updated after the snapshot): no nudge, no model call.
pi_reset
jq -n '{updatedAt: (now | todate)}' >"$stub/view.11.json"
shep --dry-run
expect "waiting: a reply since the scan: a dry run skips the nudge, says why" \
	'[[ $rc == 0 && $out == *"skip github.com/o/r#11: activity since the scan"* && $(looks "$out") != *"o/r#11  "* &&
		$out == *"1 skipped: changed since the scan"* ]]'
reply '{"action": "none", "reason": "Nothing yet."}'
shep
expect "waiting: a reply since the scan: a run drafts no nudge, no model call for it" \
	'[[ $rc == 0 && $out == *"skip github.com/o/r#11: activity since the scan"* && $(wc -l <"$stub/pi.calls") -eq 1 &&
		-z $(find "$stub/state" -path "*/11/shepherd/*" 2>/dev/null) && $out == *"1 skipped: changed since the scan"* ]]'
expect "waiting (control): Ready and waiting (16), drafted as before" '[[ -n $(find "$stub/state" -path "*/16/shepherd/*.json") ]]'
pi_reset
config '{"shepherd": {"nudge_after_days": 16}}'
shep --dry-run
expect "waiting: shepherd.nudge_after_days, 16: not after 15 days" '[[ $rc == 0 && $out != *"o/r#11  "* && $out == *"o/r#16  "* ]]'
config '{"shepherd": {"nudge_after_days": 5}}'
shep --dry-run
expect "waiting: shepherd.nudge_after_days, 5: after 6 days" '[[ $rc == 0 && $out == *"  github.com/o/r#12  waiting on alice for 6 days"* ]]'
config '{"shepherd": {"nudge_after_days": "x"}}'
shep --dry-run
expect "config: nudge_after_days must be a number" '[[ $rc == 1 ]] && grep -q "nudge_after_days must be a whole number" "$stub/err"'
rm -f "$stub/config/gh-pr-review/config.json"
# More than 10 of each: 10 listed, the most recently updated first, and how many more. Nothing else to look at.
setup '[range(30; 42) | pr(.; bob + {roles: ["reviewer"], updatedAt: ago((100 + .) * 24)})]
	+ [range(50; 61) | pr(.; {updatedAt: ago((300 + .) * 24)})]'
pi_reset
shep --dry-run
expect "housekeeping: nothing to look at, still listed" \
	'[[ $rc == 0 && $out == "Nothing for the shepherd: "*$'"'"'\n\n'"'"'"Housekeeping: 23 Stale PRs"* ]]'
expect "housekeeping: 10 of each, the most recent first, then how many more" \
	'[[ $(grep -c "^    github.com/o/r#" <<<"$out") == 20 && $(grep -m 1 "^    github" <<<"$out") == "    github.com/o/r#30  130 days  reviewer" &&
		$out == *"o/r#39  139 days  reviewer"$'"'"'\n'"'"'"    … and 2 more"$'"'"'\n'"'"'"  Yours (11):"* &&
		$out == *"o/r#59  359 days  author"$'"'"'\n'"'"'"    … and 1 more"$'"'"'\n'"'"'"  Mute them"* ]]'
expect "housekeeping (control): a dry run writes nothing" '[[ ! -e "$stub/state" && ! -s "$stub/pi.calls" ]]'
# The inbox counts them in one line, from status's cache: no gh call. Not in --json; not without a cache.
shep inbox
expect "inbox (control): no status cache, no housekeeping line" '[[ $rc == 0 && $out == "No pending proposals." ]]'
PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json >/dev/null 2>&1 || true
: >"$stub/shep.log"
shep inbox
expect "inbox: the Stale PRs counted in one line, from the status cache, no gh call" \
	'[[ $rc == 0 && $out == "No pending proposals."$'"'"'\n\n'"'"'"Housekeeping: 23 stale PRs — gh pr-review shepherd --dry-run lists them" && ! -s "$stub/shep.log" ]]'
shep inbox --json
expect "inbox --json (control): no housekeeping" '[[ $rc == 0 && $(jq -c keys <<<"$out") == "[\"generated_at\",\"proposals\",\"schema\"]" ]]'
# A partial cache (bob's searches failed: status --cached prints the rows it has, and exits 1): counted, said so.
config '{"accounts": [{"user": "me"}, {"user": "bob"}]}'
touch "$stub/fail.author.bob"
PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json >/dev/null 2>&1 || true
rm -f "$stub/fail.author.bob" "$stub/config/gh-pr-review/config.json"
: >"$stub/shep.log"
shep inbox
expect "inbox: a partial status cache: its Stale PRs counted, the account not read named, no gh call" \
	'[[ $rc == 0 && $out == "No pending proposals."$'"'"'\n\n'"'"'"Housekeeping: 23 stale PRs (partial: bob not read) — gh pr-review shepherd --dry-run lists them" &&
		! -s "$stub/shep.log" ]]'
PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json >/dev/null 2>&1 || true
shep inbox
expect "inbox (control): a full cache again: no partial note" \
	'[[ $rc == 0 && $out == *"Housekeeping: 23 stale PRs — gh pr-review shepherd --dry-run lists them" ]]'
# An ignored Stale PR is not listed.
config '{"ignore": ["o/r#30", "o/r#50"]}'
shep --dry-run
expect "housekeeping: not the ignored ones" \
	'[[ $out == *"Housekeeping: 21 Stale PRs"* && $out != *"o/r#30  "* && $out != *"o/r#50  "* ]]'
rm -f "$stub/config/gh-pr-review/config.json"

# The same, end to end: PR 20 is mine, reviewed by bob before the last push, waiting on alice for 15 days; bob is the
# first account, so status keeps his row. The nudge is read and drafted as me (the stub's gh runs as me only).
setup '{updatedAt: ago(15 * 24), reviewRequests: {nodes: [{requestedReviewer: {login: "alice"}}]},
	reviews: {nodes: [rv("bob"; "COMMENTED"; 60)]}} as $o | [pr(20; $o), pr(20; $o + {roles: ["reviewed"], login: "bob"})]'
config '{"accounts": [{"user": "bob"}, {"user": "me"}]}'
pi_reset
row=$(PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" status --json --all 2>/dev/null | jq -r '.prs[] | "\(.account) \(.roles | join(","))"' || true)
expect "author account (control): status keeps bob's row of PR 20, with both roles" '[[ $row == "bob author,reviewed" ]]'
reply '{"action": "comment.nudge", "reason": "Waiting on alice.", "body": "Hi @alice, could you have a look?"}'
shep
expect "author account: the nudge of my PR listed by bob is read and drafted as me" \
	'[[ $rc == 0 && $(field "$(proposals)" .account.user) == me && $(field "$(proposals)" .proposal.action) == comment.nudge ]] &&
		grep -q "^pr view 20 .* token=tok-me$" "$stub/shep.log"'
rm -f "$stub/config/gh-pr-review/config.json"

# ── Help ──
shep --help
expect "help: the forms, and what it can't do" \
	'[[ $rc == 0 && $out == "Usage: gh pr-review shepherd [--pr <PR-URL>] [--dry-run] [-u <login>] [--model <id>]"* && $out == *"Nothing is posted before you approve it"* && $out == *"GH_PR_REVIEW_SHEPHERD=off"* ]]'
shep --bogus
expect "help: an unknown option, refused" '[[ $rc == 1 ]] && grep -q "Unknown option for shepherd: --bogus" "$stub/err"'
out=$(bash "$root/gh-pr-review" --help)
expect "help: the script's usage names the shepherd" '[[ $out == *"gh pr-review shepherd inbox [--json] | approve <id>"* ]]'

finished=true
exit "$fail"
