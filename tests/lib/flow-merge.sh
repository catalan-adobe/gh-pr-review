#!/usr/bin/env bash
# The merge gate: the first step, before the loop check, any clone or model call. A PR GitHub can't merge as it is
# stops the run (exit 8) and its author is told in a PR comment; anything else is reviewed. --check reads it and posts
# nothing; `notice` posts the notice alone.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

clean=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n\n### Assessment\n**Ready to merge?** Yes'

# One MERGE_GATE_QUERY answer: <mergeable> <mergeStateStatus> [jq updates of the repository object]. The PR's author
# is bob, or the one the author file names.
gate() { # <mergeable> <status> [filter]
	jq -cn --arg m "$1" --arg s "$2" --arg a "$(cat "$stub/author" 2>/dev/null || echo bob)" '{data: {repository: {
		mergeCommitAllowed: true, squashMergeAllowed: true, rebaseMergeAllowed: true, pullRequest: {state: "OPEN",
		isDraft: false, mergeable: $m, mergeStateStatus: $s, canBeRebased: true, headRefOid: "head1",
		headRefName: "feature", baseRefName: "main", author: {login: $a}}}}} | .data.repository |= ('"${3:-.}"')'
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
# The CLI with these arguments (no --fresh, no -y): stdout in out.json, stderr in out.log.
cli() { # args...
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" "$@" >"$stub/out.json" 2>"$stub/out.log") && rc=0 || rc=$?
	collect
}
url=https://github.com/o/r/pull/1

# ── GitHub can merge it: reviewed ──
setup $'**Approach:** Sound' "$clean"
run
expect "clean: one read of the merge state, then the review as before" \
	'[[ $rc == 0 && $calls == 2 && $(reads) == 1 && $flag == --approve ]] && grep -qF "merge check: proceeding with the review (clean)" "$stub/out.log"'
expect "clean: the gate reads the PR's host, as the run's other gh calls" \
	'grep -q "^github.com|-|api graphql --hostname github.com .*mergeStateStatus" "$stub/gh.hosts"'
expect "clean: the gate runs before the loop check reads the rounds" \
	'[[ $(grep -n -m1 mergeStateStatus "$stub/gh.calls" | cut -d: -f1) -lt $(grep -n -m1 "pulls/1/reviews" "$stub/gh.calls" | cut -d: -f1) ]]'
expect "clean: the PR's comments are not read for a notice" '! grep -q "issues/1/comments?per_page" "$stub/gh.calls"'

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
expect "conflicts: the notice tells the author what to do, and to ask for the review again" \
	'[[ $notice == *"@bob This PR has merge conflicts with \`main\`"*"merge \`main\` into \`feature\`"*"resolve the conflicts and push. Once the PR can be merged, ask for the review again."* ]]'
expect "conflicts: the notice says no review ran, on which commit" '[[ $notice == *"merge check on \`head1\`: no review was run."* ]]'
expect "conflicts: the run says why and how to review anyway" \
	'grep -qF "Not reviewed (exit 8): the PR can'"'"'t be merged as it is. --skip-merge-check reviews it anyway." "$stub/out.log" &&
		grep -qF "✓  Notice posted → https://github.com/o/r/pull/1#issuecomment-9" "$stub/out.log"'
expect "conflicts: the notice is posted under the PR's lock, released after" '[[ ! -e "$(prdir)/lock" ]]'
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
run --no-merge-notice
expect "--no-merge-notice (the dashboard's round): exit 8, no notice" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -qF "No notice posted (--no-merge-notice)." "$stub/out.log"'
echo me >"$stub/author"
answers "$(gate CONFLICTING DIRTY)"
run
expect "my own PR: exit 8, no notice" \
	'[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]] && grep -qF "No notice posted: this is your own PR." "$stub/out.log"'
rm -f "$stub/author"
answers "$(gate CONFLICTING DIRTY)"
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->\n@bob earlier"}]' \
	>"$stub/rest-comments.json"
run
expect "already told for this head and reason: no new notice" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "The author was already told, for this commit (head1): no new notice." "$stub/out.log"'
touch "$stub/comments.partial"
run
expect "the comments read stops part way, even after a page with the notice: no notice, and it says why" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "a notice already there could not be ruled out: none posted." "$stub/out.log"'
rm -f "$stub/comments.partial"
echo '[]' >"$stub/rest-comments.json"
echo 2 >"$stub/comments.fail"
run
expect "the comments can't be read (twice): no notice" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "could not be ruled out: none posted." "$stub/out.log"'
echo 1 >"$stub/comments.fail"
run
expect "the comments read fails once: read again, and the notice posted" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
for answer in '{}' null ''; do
	printf '%s' "$answer" >"$stub/rest-comments.json"
	run
	expect "the comments read gives ${answer:-nothing}, not a list of comments: no notice" \
		'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "could not be ruled out: none posted." "$stub/out.log"'
done
echo '[]' >"$stub/rest-comments.json"
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->\n@bob meanwhile"}]' \
	>"$stub/comments.next"
run
expect "a notice posted between the first read and the one under the lock: no second one" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "The author was already told, for this commit (head1): no new notice." "$stub/out.log"'
echo '[]' >"$stub/rest-comments.json"
fast_sleep
for after in "$(gate UNKNOWN UNKNOWN '.pullRequest.state = "CLOSED"')|it is closed" "$(gate MERGEABLE CLEAN)|it can be merged now" \
	"$(gate UNKNOWN UNKNOWN)|GitHub has not said whether it can be merged" \
	"$(gate MERGEABLE BEHIND)|\`feature\` is behind \`main\`, which requires an up-to-date branch"; do
	answers "$(gate CONFLICTING DIRTY)" "${after%%|*}"
	run
	expect "the PR changed before the post (${after#*|}): no notice, it says why, and no jq error" \
		'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "Notice not posted: the PR changed since it was confirmed: ${after#*|}." "$stub/out.log" &&
			! grep -q "jq: error" "$stub/out.log"'
done
answers "$(gate CONFLICTING DIRTY)"
answers "$(gate MERGEABLE BEHIND)"
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->\n@bob earlier"}]' \
	>"$stub/rest-comments.json"
run
expect "told about conflicts, now behind: a new notice" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
jq -n '[{user: {login: "me"}, body: "<!-- gh-pr-review:merge-gate head=head0 reason=behind -->\n@bob earlier"},
	{user: {login: "dave"}, body: "<!-- gh-pr-review:merge-gate head=head1 reason=behind -->\n@bob quoted"}]' \
	>"$stub/rest-comments.json"
run
expect "told on an earlier head, or by another account: a new notice" '[[ $rc == 8 && -f "$stub/notice.json" ]]'
echo '[]' >"$stub/rest-comments.json"
echo $$ >"$stub/lock.pid"
run
expect "another run holds the PR's lock: no notice, and it says why; its lock stays" \
	'[[ $rc == 8 && ! -f "$stub/notice.json" ]] && grep -qF "Notice not posted: another run of this PR holds its lock." "$stub/out.log" &&
		[[ $(cat "$(prdir)/lock/pid") == $$ ]]'
rm -f "$stub/lock.pid"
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

# ── --check: reads the merge state, posts nothing ──
cli "$url" --check --json
expect "--check, conflicts: exit 8, nothing posted, no model call" '[[ $rc == 8 && $calls == 0 && ! -f "$stub/notice.json" ]]'
expect "--check --json: the loop decision, with the merge check's answer: the notice, its revision, told or not" \
	'jq -e --arg rev "$(jq -j .merge.notice "$stub/out.json" | shasum -a 256 | cut -d" " -f1)" ".decision == \"run\" and
		.merge.verdict == \"stop\" and .merge.reason == \"conflicts\" and .merge.head == \"head1\" and .merge.told == \"no\" and
		(.merge.notice | startswith(\"<!-- gh-pr-review:merge-gate head=head1 reason=conflicts -->\n@bob \")) and
		.merge.revision == \$rev" "$stub/out.json" >/dev/null'
answers "$(gate MERGEABLE BLOCKED)"
cli "$url" --check --json
expect "--check, can be merged: the loop check's exit, merge.verdict merge, no notice" \
	'[[ $rc == 0 ]] && jq -e ".merge | .verdict == \"merge\" and .notice == null and .revision == null and .told == null" "$stub/out.json" >/dev/null'
cli "$url" --check --json --skip-merge-check
expect "--check --skip-merge-check: merge null, the merge state not read" \
	'[[ $rc == 0 && $(reads) == 0 ]] && jq -e ".merge == null" "$stub/out.json" >/dev/null'
answers "$(gate CONFLICTING DIRTY)"
cli "$url" --check
expect "--check, text: the merge check's line, exit 8" \
	'[[ $rc == 8 ]] && grep -qF "merge check: the PR can'"'"'t be merged as it is: it has merge conflicts with \`main\`." "$stub/out.json"'

# ── the PR moved while the gate waited ──
fast_sleep
printf '%s\n' head1 head2 >"$stub/heads"
answers "$(gate UNKNOWN UNKNOWN)" "$(gate MERGEABLE CLEAN '.pullRequest.headRefOid = "head2"')"
run
expect "the gate saw another head than the PR read first: the PR read again before the loop check" \
	'[[ $rc == 0 && $calls == 2 ]] && grep -qF "The PR changed while the merge check ran: reading it again." "$stub/out.log" &&
		[[ $(grep -c -- "--json title,body" "$stub/gh.calls") == 2 ]]'
echo head1 >"$stub/heads"
answers "$(gate MERGEABLE CLEAN)"
run
expect "the same head and base: the PR read once" '[[ $rc == 0 && $(grep -c -- "--json title,body" "$stub/gh.calls") == 1 ]]'

# ── GitHub has not computed it yet, or can't be read ──
answers "$(gate UNKNOWN UNKNOWN)" "$(gate CONFLICTING DIRTY)"
rm -f "$stub/sleep.calls"
run
expect "unknown, then conflicts: read again after 2 seconds, then stop (a third read under the lock, to post)" \
	'[[ $rc == 8 && $calls == 0 && $(reads) == 3 && $(paste -sd, - <"$stub/sleep.calls") == 2 ]]'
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
expect "a read that fails is tried again (a third read under the lock, to post)" '[[ $rc == 8 && $(reads) == 3 ]]'
answers fail
run
expect "no read succeeds: a warning, and reviewed" \
	'[[ $rc == 0 && $calls == 2 && $(reads) == 4 ]] && grep -qF "Warning: could not read whether GitHub can merge the PR; reviewing it anyway." "$stub/out.log"'
answers '{"data":{"repository":{"pullRequest":null}},"errors":[{"message":"Could not resolve"}]}'
run
expect "an answer without the PR (a GraphQL error): reviewed" '[[ $rc == 0 && $calls == 2 ]]'

# ── notice: the notice alone ──
answers "$(gate CONFLICTING DIRTY)"
cli notice "$url" -y
noticed
expect "notice -y: posted, no review" \
	'[[ $rc == 0 && $calls == 0 && $(head -1 <<<"$notice") == *"reason=conflicts -->" ]] && ! grep -q "pulls/1/reviews" "$stub/gh.calls"'
cli notice "$url" </dev/null
expect "notice without -y and no terminal: shown, not posted (exit 1)" \
	'[[ $rc == 1 && ! -f "$stub/notice.json" ]] && grep -qF "@bob This PR has merge conflicts" "$stub/out.json"'
answers "$(gate MERGEABLE CLEAN)"
cli notice "$url" -y
expect "notice, the PR can be merged: nothing to post (exit 1)" \
	'[[ $rc == 1 && ! -f "$stub/notice.json" ]] && grep -qF "Nothing to post: there is no notice for this PR." "$stub/out.log"'
# As the dashboard runs it: -u (alice, whose login the wrapper gives) and the revision of the notice it showed.
mv "$stub/bin/gh" "$stub/bin/gh.real"
cat >"$stub/bin/gh" <<S
#!/usr/bin/env bash
if [[ "\${GH_TOKEN:-}" == token-alice && "\$*" == *" user --jq .login"* ]]; then echo alice; exit 0; fi
exec "$stub/bin/gh.real" "\$@"
S
chmod +x "$stub/bin/gh"
answers "$(gate CONFLICTING DIRTY)"
cli "$url" --check --json -u alice
rev=$(jq -r .merge.revision "$stub/out.json")
cli notice "$url" -u alice -y --revision "$rev"
expect "notice --revision, the text shown: posted, as alice" \
	'[[ $rc == 0 && -f "$stub/notice.json" ]] && grep -q "^github.com|token-alice|api --hostname github.com --method POST repos/o/r/issues/1/comments" "$stub/gh.hosts"'
answers "$(gate MERGEABLE BEHIND)"
cli notice "$url" -u alice -y --revision "$rev"
expect "notice --revision, the notice changed since (now behind): exit 7, nothing posted" \
	'[[ $rc == 7 && ! -f "$stub/notice.json" ]] && grep -qF "the notice is not the one shown" "$stub/out.log"'
answers "$(gate MERGEABLE CLEAN)"
cli notice "$url" -u alice -y --revision "$rev"
expect "notice --revision, the PR can be merged now: exit 7, nothing posted" '[[ $rc == 7 && ! -f "$stub/notice.json" ]]'
answers "$(gate CONFLICTING DIRTY)"
cli notice "$url" -u alice --revision "$rev"
expect "notice --revision without -y: usage" '[[ $rc == 1 && ! -f "$stub/notice.json" ]] && grep -q "^Usage: gh pr-review notice" "$stub/out.log"'
cli notice "$url" -u bob -y --revision "$rev"
expect "notice -u, a login gh has no token for: nothing posted" '[[ $rc == 1 && ! -f "$stub/notice.json" ]]'
cli notice "$url" -u alice -y --revision ''
expect "notice --revision '': a usage error, nothing posted" \
	'[[ $rc == 1 && ! -f "$stub/notice.json" && $(reads) == 0 ]] && grep -qF "Error: --revision requires the revision shown" "$stub/out.log"'
answers "$(gate CONFLICTING DIRTY)" "$(gate MERGEABLE CLEAN)"
cli notice "$url" -u alice -y --revision "$rev"
expect "notice --revision, the PR fixed between the check and the post: exit 7, nothing posted, no jq error" \
	'[[ $rc == 7 && ! -f "$stub/notice.json" ]] && grep -qF "the PR changed since it was confirmed: it can be merged now." "$stub/out.log" &&
		! grep -q "jq: error" "$stub/out.log"'
mv "$stub/bin/gh.real" "$stub/bin/gh"
