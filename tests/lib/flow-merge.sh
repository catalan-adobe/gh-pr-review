#!/usr/bin/env bash
# The merge gate: the first step, before the loop check, any clone or model call. A PR GitHub can't merge as it is
# stops the run (exit 8) and its author is told in a PR comment; anything else is reviewed.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

clean=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n\n### Assessment\n**Ready to merge?** Yes'

# One MERGE_GATE_QUERY answer: <mergeable> <mergeStateStatus> [jq updates of the repository object].
gate() { # <mergeable> <status> [filter]
	jq -cn --arg m "$1" --arg s "$2" '{data: {repository: {mergeCommitAllowed: true, squashMergeAllowed: true,
		rebaseMergeAllowed: true, pullRequest: {state: "OPEN", isDraft: false, mergeable: $m, mergeStateStatus: $s,
		canBeRebased: true, headRefOid: "head1", headRefName: "feature", baseRefName: "main"}}}}
		| .data.repository |= ('"${3:-.}"')'
}
answers() { printf '%s\n' "$@" >"$stub/merge.answers"; } # one answer per read, the last one repeated
reads() { if [[ -f "$stub/merge.calls" ]]; then wc -l <"$stub/merge.calls" | tr -d ' '; else echo 0; fi; }
notice=""
# The notice posted, if any.
noticed() { notice=$(jq -r .body "$stub/notice.json" 2>/dev/null || true); }
# A sleep that returns at once, and says how long it was asked for: the gate's waits for GitHub.
fast_sleep() {
	printf '#!/usr/bin/env bash\necho "$1" >>"%s/sleep.calls"\n' "$stub" >"$stub/bin/sleep"
	chmod +x "$stub/bin/sleep"
	rm -f "$stub/sleep.calls"
}

# ── GitHub can merge it: reviewed ──
setup $'**Approach:** Sound' "$clean"
run
expect "clean: one read of the merge state, then the review as before" \
	'[[ $rc == 0 && $calls == 2 && $(reads) == 1 && $flag == --approve ]] && grep -qF "merge check: can be merged (clean)" "$stub/out.log"'
expect "clean: the gate reads the PR's host, as the run's other gh calls" \
	'grep -q "^github.com|-|api graphql --hostname github.com .*mergeStateStatus" "$stub/gh.hosts"'
expect "clean: the gate runs before the loop check reads the rounds" \
	'[[ $(grep -n -m1 mergeStateStatus "$stub/gh.calls" | cut -d: -f1) -lt $(grep -n -m1 "pulls/1/reviews" "$stub/gh.calls" | cut -d: -f1) ]]'

for status in BLOCKED UNSTABLE HAS_HOOKS DRAFT; do
	answers "$(gate MERGEABLE "$status")"
	run
	expect "$status: reviewed" '[[ $rc == 0 && $calls == 2 && ! -f "$stub/notice.json" ]]'
done
answers "$(gate MERGEABLE BLOCKED '.pullRequest.isDraft = true')"
run
expect "a draft that can be merged: reviewed" '[[ $rc == 0 && $calls == 2 && ! -f "$stub/notice.json" ]]'

# ── conflicts ──
answers "$(gate CONFLICTING DIRTY)"
run
noticed
expect "conflicts: exit 8, no model call, nothing reviewed or posted as a review" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/posted.json" ]]'
expect "conflicts: no run folder and no loop check (the rounds are not read)" \
	'no_session && ! grep -q "pulls/1/reviews" "$stub/gh.calls"'
expect "conflicts: the notice is a PR comment, not a review" \
	'grep -q "api --hostname github.com --method POST repos/o/r/issues/1/comments --input -" "$stub/gh.calls"'
expect "conflicts: the notice starts with its marker: the head and the reason" \
	'[[ $(head -1 <<<"$notice") == "<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->" ]]'
expect "conflicts: the notice tells the author what to do" \
	'[[ $notice == *"@bob This PR has merge conflicts with \`main\`"*"merge \`main\` into \`feature\`"*"resolve the conflicts and push"* ]]'
expect "conflicts: the notice says no review ran, on which commit" '[[ $notice == *"merge check on \`head1\`: no review was run."* ]]'
expect "conflicts: the run says why and how to review anyway" \
	'grep -qF "Not reviewed (exit 8): the PR can'"'"'t be merged as it is. --skip-merge-check reviews it anyway." "$stub/out.log" &&
		grep -qF "✓  Notice posted → https://github.com/o/r/pull/1#issuecomment-9" "$stub/out.log"'
answers "$(gate CONFLICTING BLOCKED)"
run
expect "conflicts reported by mergeable alone: stop" '[[ $rc == 8 && $calls == 0 && -f "$stub/notice.json" ]]'
answers "$(gate MERGEABLE DIRTY)"
run
expect "conflicts reported by the merge state alone: stop" '[[ $rc == 8 && $calls == 0 && -f "$stub/notice.json" ]]'
answers "$(gate CONFLICTING DIRTY '.pullRequest.isDraft = true')"
run
expect "a draft with conflicts: stop" '[[ $rc == 8 && $calls == 0 && -f "$stub/notice.json" ]]'

# ── behind a base that requires an up-to-date branch ──
answers "$(gate MERGEABLE BEHIND)"
run
noticed
expect "behind: exit 8, no model call" '[[ $rc == 8 && $calls == 0 ]]'
expect "behind: the notice's reason and text" \
	'[[ $(head -1 <<<"$notice") == *"reason=behind -->" && $notice == *"\`feature\` is behind \`main\`, and this repository requires branches to be up to date"*"**Update branch**"* ]]'

# ── rebase, the only merge method, fails ──
rebase_only='.mergeCommitAllowed = false | .squashMergeAllowed = false'
answers "$(gate MERGEABLE CLEAN "$rebase_only | .pullRequest.canBeRebased = false")"
run
noticed
expect "rebase only, can't be rebased: exit 8 and the notice" \
	'[[ $rc == 8 && $calls == 0 && $(head -1 <<<"$notice") == *"reason=rebase -->" && $notice == *"rebase is the only merge method"* ]]'
answers "$(gate MERGEABLE CLEAN "$rebase_only")"
run
expect "rebase only, can be rebased: reviewed" '[[ $rc == 0 && $calls == 2 ]]'
answers "$(gate MERGEABLE CLEAN '.pullRequest.canBeRebased = false')"
run
expect "can't be rebased, but a merge commit is allowed: reviewed" '[[ $rc == 0 && $calls == 2 ]]'
answers "$(gate MERGEABLE CLEAN '.mergeCommitAllowed = false | .rebaseMergeAllowed = false | .pullRequest.canBeRebased = false')"
run
expect "can't be rebased, squash only: reviewed" '[[ $rc == 0 && $calls == 2 ]]'

# ── closed and merged: no review, no notice ──
for state in MERGED CLOSED; do
	answers "$(gate UNKNOWN UNKNOWN ".pullRequest.state = \"$state\"")"
	run
	expect "$state: exit 8, no model call and no notice" \
		'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -q "Not reviewed (exit 8): it is $(tr "[:upper:]" "[:lower:]" <<<"$state")\." "$stub/out.log"'
done
answers "$(gate UNKNOWN UNKNOWN '.pullRequest.state = "MERGED"')"
run --skip-merge-check
expect "merged, --skip-merge-check: reviewed (a review after the merge)" '[[ $rc == 0 && $calls == 2 && $(reads) == 0 ]]'

# ── when no notice is posted ──
answers "$(gate CONFLICTING DIRTY)"
run --no-post
expect "--no-post: exit 8, no notice" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -qF "No notice posted (--no-post)." "$stub/out.log"'
echo me >"$stub/author"
run
expect "my own PR: exit 8, no notice" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -qF "No notice posted: this is your own PR." "$stub/out.log"'
rm -f "$stub/author"
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->\n@bob earlier"}]' \
	>"$stub/rest-comments.json"
run
expect "already told for this head and reason: no new notice" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "The author was already told, for this commit (head1): no new notice." "$stub/out.log"'
answers "$(gate MERGEABLE BEHIND)"
run
expect "told about conflicts, now behind: a new notice" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head0 reason=behind -->\n@bob earlier"},
	{user: {login: "dave"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=behind -->\n@bob quoted"}]' \
	>"$stub/rest-comments.json"
run
expect "told on an earlier head, or by another account: a new notice" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
echo '[]' >"$stub/rest-comments.json"
run_no_y
expect "no terminal and no -y: exit 8, the notice shown, not posted" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -qF "Not posted: no terminal to ask on (-y posts it)." "$stub/out.log" &&
		grep -qF "@bob \`feature\` is behind" "$stub/out.log"'
run_tty "Post this notice on the PR? [Y/n]" n
expect "on a terminal, answered no: exit 8, not posted" '[[ $rc == 8 && ! -f "$stub/notice.json" ]]'
run_tty "Post this notice on the PR? [Y/n]" ""
expect "on a terminal, Enter: posted" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
touch "$stub/notice.fail"
run
expect "the notice can't be posted: a warning, still exit 8" \
	'[[ $rc == 8 && $calls == 0 ]] && grep -qF "Warning: could not post the notice on the PR." "$stub/out.log"'
rm -f "$stub/notice.fail"

# ── overrides ──
answers "$(gate CONFLICTING DIRTY)"
run --skip-merge-check
expect "--skip-merge-check: reviewed, the merge state not read" '[[ $rc == 0 && $calls == 2 && $(reads) == 0 ]]'
run --check
expect "--check: the loop check alone, the merge state not read" '[[ $rc == 0 && $calls == 0 && $(reads) == 0 ]]'

# ── GitHub has not computed it yet, or can't be read ──
fast_sleep
answers "$(gate UNKNOWN UNKNOWN)" "$(gate CONFLICTING DIRTY)"
run
expect "unknown, then conflicts: read again after 2 seconds, then stop" \
	'[[ $rc == 8 && $calls == 0 && $(reads) == 2 && $(paste -sd, - <"$stub/sleep.calls") == 2 ]]'
answers "$(gate UNKNOWN UNKNOWN)"
rm -f "$stub/sleep.calls"
run
expect "still unknown after 4 reads (2, 3 and 5 seconds apart): reviewed, and it says so" \
	'[[ $rc == 0 && $calls == 2 && $(reads) == 4 && $(paste -sd, - <"$stub/sleep.calls") == 2,3,5 ]] &&
		grep -qF "merge check: GitHub has not said whether the PR can be merged (unknown · unknown); reviewing it anyway." "$stub/out.log"'
answers "$(gate MERGEABLE UNKNOWN)"
run
expect "mergeable, merge state unknown (behind can't be told): read again, then reviewed" '[[ $rc == 0 && $calls == 2 && $(reads) == 4 ]]'
answers fail "$(gate CONFLICTING DIRTY)"
run
expect "a read that fails is tried again" '[[ $rc == 8 && $(reads) == 2 ]]'
answers fail
run
expect "no read succeeds: a warning, and reviewed" \
	'[[ $rc == 0 && $calls == 2 && $(reads) == 4 ]] && grep -qF "Warning: could not read whether GitHub can merge the PR; reviewing it anyway." "$stub/out.log"'
answers '{"data":{"repository":{"pullRequest":null}},"errors":[{"message":"Could not resolve"}]}'
run
expect "an answer without the PR (a GraphQL error): reviewed" '[[ $rc == 0 && $calls == 2 ]]'
