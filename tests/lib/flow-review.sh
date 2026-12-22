#!/usr/bin/env bash
# Review options, prompts, round records, and posting decisions.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

setup $'### Approach\n**Approach:** Rethink — use lib/http' 'never used'
run
expect "rethink: one model call" '[[ $calls == 1 ]]'
expect "rethink: posts the approach only" '[[ $body == *"**Approach:** Rethink"* && $body != *"never used"* ]]'
expect "rethink: requests changes" '[[ $flag == --request-changes ]]'

setup $'### Approach\n**Approach:** Rethink\n\nApproach notes: use the shared client.' 'never used'
run
expect "rethink then prose: still one model call" '[[ $calls == 1 ]]'
expect "rethink then prose: requests changes" '[[ $flag == --request-changes ]]'

setup 'no verdict here' $'**Ready to merge?** Yes, with fixes'
run
expect "missing verdict: code review still runs" '[[ $calls == 2 ]]'
expect "qualified yes: comment, not approve" '[[ $flag == --comment ]]'

# A code review of only whitespace is a failed run: nothing posted.
setup $'**Approach:** Sound' $'  \n\t\n   '
run
expect "empty code review: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "the code review came back empty" "$stub/out.log"'
expect "empty code review: names the session" 'grep -q "gh-pr-review/github.com/o/r/1/run-" "$stub/out.log"'

# A NUL byte is not whitespace to grep, but bash drops it when it loads the review: what is posted is empty.
# Written to review.out directly, since a bash argument cannot carry a NUL.
setup $'**Approach:** Sound' ''
printf '\0\n' >"$stub/review.out"
run
expect "a code review of a NUL byte: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "the code review came back empty" "$stub/out.log"'

setup 'unused' $'**Ready to merge?** No' 5
run --skip-approach
expect "skip-approach: discussion fetch failure fails the run" '[[ $rc != 0 && -z $flag ]]'
expect "discussion fetch fails: exit 1, the run folder named, the lock released" \
	'[[ $rc == 1 && $(runs) == run-* && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'

setup 'unused' $'**Ready to merge?** No'
run --skip-approach
expect "skip-approach: one model call" '[[ $calls == 1 ]]'
expect "skip-approach: code prompt points to the discussion" 'grep -q "context/pr-discussion.md" "$stub/code-prompt.txt"'
expect "skip-approach: no approach in body" '[[ $rc == 0 && $body != *"Approach"* ]]'
expect "skip-approach: posts the code review and its decision" '[[ $flag == --request-changes && $body == *"**Ready to merge?** No"* ]]'
setup $'**Approach:** Sound' "$clean" 0 owner
run
expect "owner pass fails: run fails" '[[ $rc != 0 ]]'
expect "owner pass fails: no code review" '[[ $calls == 1 ]]'
expect "owner pass fails: nothing posted" '[[ -z $flag ]]'

setup $'**Approach:** Sound' "$clean" 0 code
run
expect "code review fails: run fails" '[[ $rc != 0 ]]'
expect "code review fails: nothing posted" '[[ -z $flag ]]'
expect "code review fails: names the session" 'grep -q "gh-pr-review/github.com/o/r/1/run-" "$stub/out.log"'
setup $'**Approach:** Sound' "$clean"
run --instructions 'Focus on db/ and $(skip) nits'
expect "instructions: owner prompt gets them" 'grep -qF "Focus on db/ and \$(skip) nits" "$stub/owner-prompt.txt"'
expect "instructions: code prompt gets them" 'grep -qF "Focus on db/ and \$(skip) nits" "$stub/code-prompt.txt"'
expect "instructions: owner prompt has them before the steps" '[[ $(grep -n -e "Reviewer instructions" -e "^## Steps" "$stub/owner-prompt.txt" | head -1) == *instructions* ]]'
expect "instructions: both prompts say not to quote them" 'grep -q "do not quote" "$stub/owner-prompt.txt" && grep -q "do not quote" "$stub/code-prompt.txt"'
expect "instructions: not posted" '[[ $rc == 0 && $body != *"Focus on db/"* ]]'

setup $'**Approach:** Sound' "$clean"
run
expect "no instructions: no section in either prompt" '! grep -q "Reviewer instructions" "$stub/owner-prompt.txt" "$stub/code-prompt.txt"'

setup 'unused' 'unused'
run --instructions
expect "instructions without a value: fails before any model call" '[[ $rc != 0 && $calls == 0 ]] && grep -q "requires" "$stub/out.log"'
setup 'unused' 'unused'
run --instructions --no-post
expect "instructions followed by a flag: fails, nothing posted" '[[ $rc != 0 && $calls == 0 && -z $flag ]]'
setup $'**Approach:** Sound' "$clean"
run --instructions $'- focus on db/\n- skip nits'
expect "instructions as a bullet list: accepted" '[[ $rc == 0 ]] && grep -qF -- "- skip nits" "$stub/code-prompt.txt"'
setup 'unused' 'unused'
run --instructions ' '
expect "blank instructions: fails before any model call" '[[ $rc != 0 && $calls == 0 ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes'
touch "$stub/git.far-base"
run
expect "merge-base past the depth: deepens the PR and the base once, then reviews" '[[ $rc == 0 && $calls == 2 && $(grep -c -- "--deepen 200" "$stub/git.deepened") == 2 ]] && grep -q "+refs/pull/1/head:refs/pr-review/github.com/o/r/1/head" "$stub/git.deepened" && grep -q "+refs/heads/main:refs/pr-review/github.com/o/r/1/base" "$stub/git.deepened"'
expect "merge-base past the depth: the deepen uses the credential helper, for the PR's host only" \
	'[[ $(grep -c " credential.helper= .*credential.https://github.com.helper=!gh auth git-credential" \
		"$stub/git.deepened") == 2 ]] &&
		! grep -q "credential.helper=!" "$stub/git.deepened"'
setup $'**Approach:** Sound' $'**Ready to merge?** Yes'
echo never >"$stub/git.far-base"
run
expect "merge-base still missing after the deepen: refuses, no review" '[[ $rc == 1 && $calls == 0 && -z $flag ]] && grep -q "Refusing to review a partial diff" "$stub/out.log"'

# ── round records
block=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** Yes with fixes\n\n'"$block"
run
expect "records: the code prompt asks for the findings block" 'grep -q "json findings" "$stub/code-prompt.txt"'
expect "records: the findings block is not posted" '[[ $rc == 0 && $body != *"json findings"* && $body == *"thing breaks"* ]]'
expect "records: one round marker is posted" '[[ $(grep -c "gh-pr-review:round" <<<"$body") == 1 ]]'
expect "records: the marker follows the generated marker" '[[ $body == "<!-- gh-pr-review generated -->"$'"'"'\n'"'"'"<!-- gh-pr-review:round "* ]]'
expect "records: round.json has the model findings" '[[ $(jq -r ".source, .round, .findings[0].id, .findings[0].file, .preview, .decision" <<<"$record" | paste -sd, -) == "model,1,F1,a.js,false,approve" ]]'
expect "records: posted.md is the posted body" '[[ -f $(prdir)/round-1/posted.md ]]'
expect "state: a posted run ends in round-1/, the path printed, the lock released" \
	'[[ $(runs) == round-1 && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/round-1" "$stub/out.log"'
old_umask=$(umask)
umask 022
run --no-post
umask "$old_umask"
expect "state: under umask 022, the PR folder and the run folder are 0700" \
	'[[ $rc == 0 && $(mode "$(prdir)") == drwx------ && $(runs) == preview-* && $(mode "$(prdir)/$(runs)") == drwx------ ]]'
sleep 60 &
live=$!
echo "$live" >"$stub/lock.pid"

run
expect "state: a live lock refuses a second run" \
	'[[ $rc == 1 && $calls == 0 && -z $flag && $(cat "$(prdir)/lock/pid") == "$live" ]] && no_session &&
		grep -qF "another review of this PR is running (pid $live)" "$stub/out.log"'
run --check
expect "state: --check takes no lock" '[[ $rc == 0 && $(cat "$(prdir)/lock/pid") == "$live" ]]'
kill "$live"
wait "$live" 2>/dev/null || true
run
expect "state: a stale lock is taken over" \
	'[[ $rc == 0 && -n $flag && $(runs) == round-1 && ! -e $(prdir)/lock ]] && grep -q "taking over the lock" "$stub/out.log"'
rm -f "$stub/lock.pid"
# GH_PR_REVIEW_STATE=./state: against the folder the run starts in, for the whole run (the review cds into the checkout).
GH_PR_REVIEW_STATE=./state run
rel="$stub/work/state/github.com/o/r/1"
expect "state: a relative GH_PR_REVIEW_STATE is the launch folder's, for the whole run" \
	'[[ $rc == 0 && -n $flag && -f $rel/round-1/posted.md && -f $rel/round-1/context/pr-body.md && -f $rel/round-1/round.json ]] &&
		grep -qF "Session: $rel/round-1" "$stub/out.log"'
expect "state: a relative GH_PR_REVIEW_STATE, the lock released and nothing in the checkout" \
	'[[ ! -e $rel/lock && ! -e $rel/round-1/repo/state && -z $(runs) ]]'
# XDG_STATE_HOME=./state, GH_PR_REVIEW_STATE unset: a relative XDG_STATE_HOME is invalid (XDG spec), so ignored: the
# default folder under HOME, nothing in the launch folder or the checkout.
rm -rf "$stub/work/state"
XDG_STATE_HOME=./state run
expect "state: a relative XDG_STATE_HOME is ignored, the default folder instead" \
	'[[ $rc == 0 && -n $flag && $(runs) == round-1 && -f $(prdir)/round-1/context/pr-body.md && -f $(prdir)/round-1/round.json ]] &&
		grep -qF "Session: $(prdir)/round-1" "$stub/out.log"'
expect "state: a relative XDG_STATE_HOME, the lock released and nothing in the launch folder or the checkout" \
	'[[ ! -e $(prdir)/lock && ! -e $stub/work/state && ! -e $(prdir)/round-1/repo/state ]]'

# The bullet has no location: a located one must match a block entry's location (block_covers_markdown).
block=$'```json findings\n[{"severity":"important","file":"secret/plan.md","line":3,"title":"SECRET note from the instructions"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **Thing breaks.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: text only in the findings block is not posted" \
	'[[ $rc == 0 && $body == *"gh-pr-review:round"* && $body != *SECRET* && $body != *secret/plan.md* ]]'
expect "records: round.json keeps it" '[[ $(jq -r ".source, .findings[0].title" <<<"$record" | paste -sd, -) == "model,SECRET note from the instructions" ]]'

setup $'**Approach:** Sound' "$(head -c 59990 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** No'
run
expect "records: no room for the marker posts the header only, with a warning" \
	'[[ $rc == 0 && $body == "<!-- gh-pr-review generated -->"$'"'"'\n'"'"'"**Approach:** Sound"* && $body != *"gh-pr-review:round"* ]] &&
		grep -q "no room for its round marker" "$stub/out.log"'
expect "records: round.json keeps the posted record" '[[ $(jq -r ".round, .preview, .decision" <<<"$record" | paste -sd, -) == "1,false,request-changes" ]]'
# GitHub has no record of this round, so the warning tells where the local one is: a place that is still there once the
# run folder has its final name. Every path the warning names exists after the run, and its round.json is in the
# run folder printed at the end.
warned_paths_exist() {
	local warn w
	warn=$(grep -A1 "no room for its round marker" "$stub/out.log" | sed -n 2p)
	[[ "$warn" == *round.json* ]] || return 1
	for w in $warn; do
		w=${w%[.,:]}
		[[ "$w" != /* || -e "$w" ]] || return 1
	done
}
expect "records: no room for the marker, the record the warning points to is there after the run" \
	'warned_paths_exist && grep -q "round.json.*Session" "$stub/out.log" &&
		[[ -f "$(sed -n "s/^    Session: //p" "$stub/out.log" | tail -1)/round.json" ]]'

# Room for the minimal marker, not for the counts: the marker says the findings are missing, and the counts come back
# from the Markdown.
setup $'**Approach:** Sound' $'#### 🚨 Critical (Must Fix Before Merge)\n- **`a.js:1` — boom.**\n\n'"$(head -c 59600 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** No'
run
expect "records: no room for the counts posts the minimal marker" \
	'[[ $rc == 0 && $(sed -n 2p <<<"$body") == "<!-- gh-pr-review:round {\"schema\":1,\"round\":1,\"findings_dropped\":true,\"last_ids\":{\"F\":1,\"L\":0}} -->" ]] &&
		! grep -q "no room for its round marker" "$stub/out.log"'
jq -n --arg body "$body" '[{id: 1, user: {login: "me", type: "User"}, state: "CHANGES_REQUESTED", commit_id: "head1",
	submitted_at: "2026-05-01T10:00:00Z", body: $body}]' >"$stub/rest-reviews.json"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "records: a minimal marker reads back with the Markdown's counts and findings_dropped" \
	'[[ $rc == 0 && $(jq -c ".records[0] | [.round, .findings_dropped, .counts.critical, .counts.open_blocking, .last_ids.F, has(\"findings\")]" "$stub/rounds.json") == "[1,true,1,1,1,false]" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** No'
run
expect "records: no block falls back to parsing" '[[ $rc == 0 && $(jq -r ".source, .findings[0].severity, .counts.open_blocking" <<<"$record" | paste -sd, -) == "parsed,critical,1" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** Yes with fixes\n\n```json findings\n[{"level":"critical","file":"b.js","line":9,"title":"data loss"}]\n```'
run
expect "records: an unusable block entry falls back to parsing the whole round" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,b.js" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`n.go:4` — Nil dereference.**\n\n**Ready to merge?** No\n\n```json findings\n[{"id":"F999","status":"open","title":"Nil dereference"}]\n```'
run
expect "records: an invented ID without a severity falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .findings[0].id, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,F1,n.go" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** Yes with fixes\n\n```json findings\n[]\n```'
run
expect "records: an empty block next to a Critical bullet falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .counts.open_blocking, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,1,b.js" ]] &&
		grep -q "does not match the review" "$stub/out.log"'

# Two JSON values in one fence: not one array, so the Markdown is the record, and the marker is posted.
block=$'```json findings\n[]\n[{"severity":"critical","file":"b.js","line":9,"title":"data loss"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: two JSON values in the findings block fall back to the Markdown, with a record and a marker" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .preview" <<<"$record" | paste -sd, -) == "parsed,1,false" &&
		$body == *"gh-pr-review:round"* ]] && grep -q "does not match the review" "$stub/out.log"'

block=$'```json findings\n[{"severity":"critical","file":"a.go","line":10,"title":"one"},{"severity":"critical","file":"a.go","line":10,"title":"two"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`a.go:10` — one.**\n- **`b.go:11` — two.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: a block repeating one blocker's location falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -c "[.source, [.findings[] | .file]]" <<<"$record") == "[\"parsed\",[\"a.go\",\"b.go\"]]" ]]'

# A real reply (PR #8, round 4): the Markdown gives ranges (gh-pr-review:974–977), the block a line inside each.
setup $'### Approach\n**Approach:** Questionable' "$(cat "$root/tests/fixtures/reviews/pr8-round4-model.md")"
run
expect "records: Markdown ranges match the block's lines inside them, so the block is the record" \
	'[[ $rc == 0 && $(jq -c "[.source, (.findings | length), [.findings[].line], .counts.open_blocking]" <<<"$record") == \
		"[\"model\",7,[976,1031,260,88,885,173,129],4]" ]] && ! grep -q "does not match the review" "$stub/out.log"'

setup $'### Approach\n**Approach:** Rethink' 'never used'
run
expect "records: a Rethink has no code review" '[[ $(jq -r ".code_review, .counts.open_blocking" <<<"$record" | paste -sd, -) == "false,null" ]]'
expect "records: a Rethink posts its marker" '[[ $body == *"gh-pr-review:round"* ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"severity":"minor","file":"c.js","line":1,"title":"nit"}]\n```'
prev='{"schema":1,"round":2,"head_sha":"old","findings":[{"id":"F1","severity":"minor","status":"new"},{"id":"F3","severity":"important","status":"new"}]}'
jq -n --arg prev "<!-- gh-pr-review:round $prev -->" '[
	{user: {login: "x", type: "User"}, state: "COMMENTED", commit_id: "c1", submitted_at: "2026-01-01T00:00:00Z", body: "<!-- gh-pr-review generated -->\nold round"},
	{user: {login: "y", type: "User"}, state: "COMMENTED", commit_id: "c2", submitted_at: "2026-01-02T00:00:00Z", body: "a human review"},
	{user: {login: "x", type: "User"}, state: "COMMENTED", commit_id: "old", submitted_at: "2026-01-03T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $prev + "\nround two")}]' >"$stub/rest-reviews.json"
run
expect "records: earlier generated reviews count as rounds" '[[ $(jq -r ".round" <<<"$record") == 3 ]]'
expect "records: finding IDs continue from the previous record" '[[ $(jq -r ".findings[0].id, .previous_head_sha" <<<"$record" | paste -sd, -) == "F4,old" ]]'

# F7 two rounds back; the last marker was compacted (no findings) by an older version (no last_ids).
compacted='{"schema":1,"round":2,"head_sha":"old","findings_dropped":true,"counts":{"open_blocking":0,"critical":0,"important":0,"minor":0}}'
jq -n --arg r1 '<!-- gh-pr-review:round {"schema":1,"round":1,"findings":[{"id":"F7","severity":"minor"}]} -->' \
	--arg r2 "<!-- gh-pr-review:round $compacted -->" '[
	{user: {login: "x"}, commit_id: "c1", submitted_at: "2026-01-01T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $r1)},
	{user: {login: "x"}, commit_id: "old", submitted_at: "2026-01-02T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $r2)}]' \
	>"$stub/rest-reviews.json"
run
expect "records: IDs continue after the highest in the whole history" \
	'[[ $(jq -c "[.round, .findings[0].id, .last_ids.F]" <<<"$record") == "[3,\"F8\",8]" ]]'
expect "records: the marker keeps last_ids" '[[ $body == *"\"last_ids\":{\"F\":8,\"L\":0}"* ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
run --no-post
expect "records: --no-post keeps a preview record and posts nothing" '[[ -z $flag && $(jq -r ".preview, .decision" <<<"$record" | paste -sd, -) == "true,null" ]]'
expect "state: an external --no-post run saves a publishable preview-job-<id>/ and registers a dashboard job" \
	'[[ $(runs) =~ ^preview-job-([0-9]+-[0-9]+-[0-9]+)$ ]] && ext_id=${BASH_REMATCH[1]} &&
		grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log" &&
		[[ -f "$(prdir)/$(runs)/preview.json" ]] &&
		[[ -f "$stub/home/.local/state/gh-pr-review/jobs/$ext_id.json" &&
			"$(cat "$stub/home/.local/state/gh-pr-review/jobs/$ext_id.exit")" == 0 ]] &&
		jq -e --arg id "$ext_id" ".id == \$id and .kind == \"preview\" and .external == true and .has_preview == true and .login == \"me\" and .pr == \"github.com/o/r#1\"" \
			"$stub/home/.local/state/gh-pr-review/jobs/$ext_id.json" >/dev/null'
GH_PR_REVIEW_JOB_ID=999-1-1 run --no-post
expect "state: a --no-post run with GH_PR_REVIEW_JOB_ID skips external registration and ends in preview-<time>/" \
	'[[ $(runs) =~ ^preview-[0-9]{8}T[0-9]{6}$ && ! -e "$stub/home/.local/state/gh-pr-review/jobs" ]] &&
		grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'

# SIGTERM and SIGHUP to an external CLI run while pi is running must stop the pi child before releasing locks and
# record a non-zero stopped outcome (never exit 0), even when ps fails and pi (plus a tool subprocess, including one
# detached in its own session) ignore SIGTERM.
run_signal_case() { # <label> <sig: TERM|HUP> <want-rc> <ignore-term: true|false> <fail-ps: true|false> [detach-sub: true|false]
	local label=$1 sig=$2 want_rc=$3 ignore_term=$4 fail_ps=$5 detach_sub=${6:-false} ps_dir="" timed_out=false pi_alive=false sub_alive=false
	setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
	fresh
	mv "$stub/bin/pi" "$stub/bin/pi.real"
	if [[ "$detach_sub" == true ]]; then
		cat >"$stub/bin/pi" <<S
#!/usr/bin/env bash
$([[ "$ignore_term" == true ]] && echo "trap '' TERM")
python3 -c 'import os, signal, sys, time
if sys.argv[1] == "true":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
os.setsid()
with open(sys.argv[2], "w") as f:
    f.write(str(os.getpid()) + "\n")
time.sleep(15)' "$ignore_term" "$stub/term-sub.pid" &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$stub/term-sub.pid" ]] && break
	sleep 0.1
done
echo "\$\$" >"$stub/term-pi.pid"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done
S
	else
		cat >"$stub/bin/pi" <<S
#!/usr/bin/env bash
$([[ "$ignore_term" == true ]] && echo "trap '' TERM")
( $([[ "$ignore_term" == true ]] && echo "trap '' TERM;") exec sleep 15 ) &
sub=\$!
echo "\$sub" >"$stub/term-sub.pid"
echo "\$\$" >"$stub/term-pi.pid"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done
S
	fi
	chmod +x "$stub/bin/pi"
	if [[ "$fail_ps" == true ]]; then
		ps_dir=$(mktemp -d)
		printf '#!/usr/bin/env bash\nexit 1\n' >"$ps_dir/ps"
		chmod +x "$ps_dir/ps"
	fi
	(cd "$stub/work" && HOME="$stub/home" PATH="${ps_dir:+$ps_dir:}$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		exec "$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --fresh -y --no-post >"$stub/out.log" 2>&1) &
	term_cli=$!
	for _ in $(seq 1 100); do
		[[ -s "$stub/term-pi.pid" ]] && break
		sleep 0.1
	done
	term_pi=$(cat "$stub/term-pi.pid" 2>/dev/null || true)
	term_sub=$(cat "$stub/term-sub.pid" 2>/dev/null || true)
	kill "-$sig" "$term_cli" 2>/dev/null || true
	for _ in $(seq 1 120); do
		kill -0 "$term_cli" 2>/dev/null || break
		sleep 0.1
	done
	if kill -0 "$term_cli" 2>/dev/null; then
		timed_out=true
		kill -KILL "$term_cli" 2>/dev/null || true
	fi
	wait "$term_cli" && rc=0 || rc=$?
	[[ -n "$term_pi" ]] && kill -0 "$term_pi" 2>/dev/null && pi_alive=true
	[[ -n "$term_sub" ]] && kill -0 "$term_sub" 2>/dev/null && sub_alive=true
	# Explicit cleanup so a regression never leaves the simulated reviewer or its subprocess running.
	[[ -z "$term_pi" ]] || kill -KILL "$term_pi" 2>/dev/null || true
	[[ -z "$term_sub" ]] || kill -KILL "$term_sub" 2>/dev/null || true
	mv "$stub/bin/pi.real" "$stub/bin/pi"
	rm -f "$stub/term-pi.pid" "$stub/term-sub.pid"
	[[ -z "$ps_dir" ]] || rm -rf "$ps_dir"
	term_job=""
	for term_job in "$stub/home/.local/state/gh-pr-review/jobs"/*.json; do
		[[ -f "$term_job" ]] || term_job=""
		break
	done
	term_id=$(basename "${term_job%.json}")
	expect "$label" \
		'[[ "$timed_out" == false && $rc == "$want_rc" && -n "$term_pi" && -n "$term_sub" ]] &&
			[[ "$pi_alive" == false && "$sub_alive" == false ]] &&
			[[ ! -e "$(prdir)/lock" && -n "$term_job" ]] &&
			[[ "$(cat "$stub/home/.local/state/gh-pr-review/jobs/$term_id.exit" 2>/dev/null)" == "$want_rc" ]] &&
			jq -e ".stop_requested == true" "$term_job" >/dev/null'
}
run_signal_case "signal: SIGTERM stops the active pi child and subprocess before unlocking (exit 143)" TERM 143 false false false
run_signal_case "signal: SIGHUP stops the active pi child and subprocess before unlocking (exit 129)" HUP 129 false false false
run_signal_case "signal: SIGTERM with failing ps and TERM-ignoring pi+subprocess still kills both (exit 143)" TERM 143 true true false
if command -v python3 >/dev/null 2>&1; then
	run_signal_case "signal: SIGTERM with failing ps still kills a setsid-detached TERM-ignoring subprocess (exit 143)" TERM 143 true true true
fi

# Dashboard-launched jobs (GH_PR_REVIEW_JOB_ID set) stopped with a group SIGTERM must still isolate pi into its
# own process group so a TERM-responsive pi cannot exit and reparent a setsid-detached tool before `gh-pr-review`
# snapshots its descendants, AND a TERM-ignoring pi+subprocess still get cleaned up by `gh-pr-review` (while the
# launcher wrapper waits for lingering group members when `gh` exits early).
if command -v python3 >/dev/null 2>&1; then
	setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
	fresh
	mv "$stub/bin/pi" "$stub/bin/pi.real"
	cat >"$stub/bin/pi" <<S
#!/usr/bin/env bash
python3 -c 'import os, sys, time
os.setsid()
with open(sys.argv[1], "w") as f:
    f.write(str(os.getpid()) + "\n")
time.sleep(15)' "$stub/term-sub.pid" &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$stub/term-sub.pid" ]] && break
	sleep 0.1
done
echo "\$\$" >"$stub/term-pi.pid"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done
S
	chmod +x "$stub/bin/pi"
	set -m
	(
		set +m
		cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' GH_PR_REVIEW_JOB_ID=123-456-1 \
			exec "$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --fresh -y --no-post >"$stub/out.log" 2>&1
	) &
	dash_wrap=$!
	set +m
	for _ in $(seq 1 100); do
		[[ -s "$stub/term-pi.pid" ]] && break
		sleep 0.1
	done
	term_pi=$(cat "$stub/term-pi.pid" 2>/dev/null || true)
	term_sub=$(cat "$stub/term-sub.pid" 2>/dev/null || true)
	kill -TERM -- -"$dash_wrap" 2>/dev/null || true
	timed_out=false
	for _ in $(seq 1 100); do
		kill -0 "$dash_wrap" 2>/dev/null || break
		sleep 0.1
	done
	if kill -0 "$dash_wrap" 2>/dev/null; then
		timed_out=true
		kill -KILL -- -"$dash_wrap" 2>/dev/null || true
	fi
	wait "$dash_wrap" && rc=0 || rc=$?
	pi_alive=false
	sub_alive=false
	[[ -n "$term_pi" ]] && kill -0 "$term_pi" 2>/dev/null && pi_alive=true
	[[ -n "$term_sub" ]] && kill -0 "$term_sub" 2>/dev/null && sub_alive=true
	[[ -z "$term_pi" ]] || kill -KILL "$term_pi" 2>/dev/null || true
	[[ -z "$term_sub" ]] || kill -KILL "$term_sub" 2>/dev/null || true
	mv "$stub/bin/pi.real" "$stub/bin/pi"
	rm -f "$stub/term-pi.pid" "$stub/term-sub.pid"
	expect "signal: dashboard group SIGTERM stops TERM-responsive pi and setsid-detached subprocess before unlocking" \
		'[[ "$timed_out" == false && $rc == 143 && -n "$term_pi" && -n "$term_sub" &&
			"$pi_alive" == false && "$sub_alive" == false && ! -e "$(prdir)/lock" ]]'
fi

saved_later=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n\n'
saved_later+=$'<details><summary>Later (1)</summary>\n\n- **`z.js:3`** — cache key ignores the tenant (reachable).\n\n</details>\n\n'
saved_later+=$'**Ready to merge?** Yes\n\n```json findings\n[{"severity":"minor","file":"z.js","line":3,"title":"cache key ignores the tenant","origin":"reachable","later":true}]\n```'
setup '**Approach:** Sound' "$saved_later"
reviewed_head=1111111111111111111111111111111111111111
reviewed_base=3333333333333333333333333333333333333333
printf '%s\n' "$reviewed_head" >"$stub/heads"
printf '%s\n' "$reviewed_base" >"$stub/git.base"
mv "$stub/bin/gh" "$stub/bin/gh.real"
cat >"$stub/bin/gh" <<'S'
#!/usr/bin/env bash
dir="${0%/*}/.."
case "$*" in
"auth token --hostname github.com --user me") echo token-alice ;;
*"--json state,headRefOid,baseRefName,baseRefOid,author"*)
	jq -nc --arg head "$(cat "$dir/publish-head" 2>/dev/null || cat "$dir/heads")" \
		--arg base "$(cat "$dir/base-tip" 2>/dev/null || cat "$dir/git.base")" \
		'{state: "OPEN", headRefOid: $head, baseRefName: "main", baseRefOid: $base, author: {login: "bob"}}' ;;
*"repos/o/r/compare/"*)
	base=$(cat "$dir/base-tip" 2>/dev/null || cat "$dir/git.base")
	head=$(cat "$dir/heads")
	[[ " $* " == *" repos/o/r/compare/$base...$head?per_page=1 "* && ! -f "$dir/compare.fail" ]] || exit 1
	cat "$dir/merge-base" 2>/dev/null || cat "$dir/git.base" ;;
*"--json title,body,headRefName,headRefOid,baseRefName,author,"*)
	if [[ -f "$dir/own-pr" ]]; then
		set -o pipefail
		"$0.real" "$@" | jq '.author.login = "me"'
	else
		exec "$0.real" "$@"
	fi ;;
*) exec "$0.real" "$@" ;;
esac
S
chmod +x "$stub/bin/gh"
run --no-post --preview-id 123-456-1
expect "saved review: generation posts nothing" '[[ $rc == 0 && $calls == 2 && -z $flag && $(runs) == preview-job-123-456-1 ]]'
preview_cmd() {
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" \
		"$ext_bash" "$root/gh-pr-review" preview https://github.com/o/r/pull/1 123-456-1 "$@") >"$stub/out.log" 2>&1 && rc=0 || rc=$?
	collect
}
preview_cmd
saved=$(cat "$stub/out.log")
revision=$(jq -r .revision <<<"$saved" 2>/dev/null || true)
expect "saved review: the read shows account, event and exact review" \
	'[[ $rc == 0 && -z $flag && $(jq -r .account <<<"$saved") == me && $(jq -r .decision <<<"$saved") == approve &&
		$(jq -r .body <<<"$saved") == *"Ready to merge?"* ]]'
preview_cmd --post --revision "$revision" -u me
expect "saved review: cannot post without explicit confirmation" '[[ $rc == 1 && -z $flag ]]'
preview_cmd --post --revision "$revision" -u alice -y
expect "saved review: cannot post as the wrong account" '[[ $rc == 1 && -z $flag ]]'
preview_cmd --post --revision 0000000000000000000000000000000000000000000000000000000000000000 -u me -y
expect "saved review: refuses a different revision" '[[ $rc == 7 && -z $flag ]]'
echo 2222222222222222222222222222222222222222 >"$stub/publish-head"
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: refuses a changed head" '[[ $rc == 1 && -z $flag ]] && grep -q "the PR changed" "$stub/out.log"'
rm "$stub/publish-head"
echo 4444444444444444444444444444444444444444 >"$stub/base-tip"
echo 5555555555555555555555555555555555555555 >"$stub/merge-base"
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: refuses a changed merge base even on the same head and target branch" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "merge base changed" "$stub/out.log"'
rm "$stub/merge-base"
touch "$stub/compare.fail"
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: refuses an unverifiable merge base" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "could not verify.*merge base" "$stub/out.log"'
rm "$stub/compare.fail"
rounds_with 1 >"$stub/rest-reviews.json"
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: refuses a new round" '[[ $rc == 6 && -z $flag ]]'
echo '[]' >"$stub/rest-reviews.json"
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: a base tip advance with the same merge base still publishes exactly the shown review" \
	'[[ $rc == 0 && $calls == 2 && $flag == --approve && $commit == "$reviewed_head" && $(runs) == round-1 &&
		$(jq -r .preview <<<"$record") == false && ! -e "$(prdir)/lock" ]] &&
		[[ $(tail -n +3 "$(prdir)/round-1/posted.md") == "$(jq -r .body <<<"$saved")" ]]'
expect "saved review: Later stays in the body and record, but publishing writes only the review" \
	'[[ $body == *"cache key ignores the tenant"* && $(jq -c "[.later[0].id, .follow_up.items]" <<<"$record") == "[\"L1\",[]]" &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c .follow_up.items) == "[]" &&
		$(grep -E -- "--method (POST|PATCH|PUT|DELETE)" "$stub/gh.calls") == *"--method POST repos/o/r/pulls/1/reviews "* &&
		$(grep -Ec -- "--method (POST|PATCH|PUT|DELETE)" "$stub/gh.calls") == 1 ]]'
preview_cmd --post --revision "$revision" -u me -y
expect "saved review: cannot be posted twice" '[[ $rc == 1 && $(grep -c -- "--method POST" "$stub/gh.calls") == 1 ]]'
touch "$stub/own-pr"
run --no-post --preview-id 123-456-1
expect "saved review: on one's own PR, the job log announces the comment downgrade" \
	'[[ $rc == 0 && -z $flag ]] && grep -q "on your own PR; saving the preview as a comment" "$stub/out.log" &&
		grep -q "Saved review type: comment" "$stub/out.log"'
preview_cmd
expect "saved review: on one's own PR, the saved type agrees with the job log" \
	'[[ $rc == 0 && $(jq -r .decision "$stub/out.log") == comment ]]'

# A jq that breaks the record: it fails, or prints a non-record, when asked to build one; or (posted) it fails the
# final build of the posted record. Other calls pass through.
for mode in fail junk; do
	setup $'**Approach:** Sound' "$clean"
	break_record "$mode"
	run
	expect "record $mode: the review is still posted, without a marker" \
		'[[ $rc == 0 && $body == *"Ready to merge?"* && $body != *"gh-pr-review:round"* ]] &&
			grep -q "could not write the round record" "$stub/out.log"'
	expect "record $mode: no record, so a bare yes comments instead of approving" \
		'[[ $flag == --comment && -z $record ]] && grep -q "posting as comment, not approve" "$stub/out.log"'
done

setup $'**Approach:** Sound' "$clean"
break_record posted
run_tty "Post as review" ""
expect "posted record fails, default approve taken at the prompt: posts as comment, without a marker" \
	'[[ $rc == 0 && $flag == --comment && $body != *"gh-pr-review:round"* ]] &&
		grep -q "posting as comment, not approve" "$stub/out.log" && grep -q "Enter = approve" "$stub/out.log"'
run_tty "Post as review" a
expect "posted record fails, approve typed at the prompt: stays an approval" '[[ $rc == 0 && $flag == --approve ]]'

# A valid preview that is gone by the time the review is posted: no posted record, so no marker and no automatic
# approval; an approval chosen at the prompt stays.
setup $'**Approach:** Sound' "$clean"
touch "$stub/record.vanish"
run
expect "preview emptied before posting: a bare yes posts as comment, without a marker" \
	'[[ $rc == 0 && $flag == --comment && $body == *"Ready to merge?"* && $body != *"gh-pr-review:round"* ]] &&
		grep -q "could not write the posted round record" "$stub/out.log" && grep -q "posting as comment, not approve" "$stub/out.log"'
run_tty "Post as review" a
expect "preview emptied before posting, approve typed at the prompt: stays an approval" '[[ $rc == 0 && $flag == --approve ]]'
