#!/usr/bin/env bash
# Loop stops, warnings, history checks, and overrides.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

# ── loop check
comment_by() { # login type -> one issue comment after the last round
	jq -n --arg login "$1" --arg type "$2" '[{user: {login: $login, type: $type}, created_at: "2026-02-01T00:00:00Z", body: "a reply"}]'
}

setup $'**Approach:** Sound' "$clean"
rounds_with 9 12 8 10 >"$stub/rest-reviews.json"
run
expect "loop stop: exit 3 with -y" '[[ $rc == 3 && $calls == 0 && -z $flag ]]'
expect "loop stop: no clone" 'no_session'
expect "loop stop: the diagnosis" 'grep -q "Loop check for round 5: stop" "$stub/out.log"'
expect "loop stop: the diagnosis in loop-check.md" '[[ $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]]'
run_no_y
expect "loop stop: no terminal, no prompt, exit 3" '[[ $rc == 3 && $calls == 0 ]] && ! grep -q "anyway? \[y/N\]" "$stub/out.log"'
run_tty "anyway?" $'\004'
expect "loop stop, in a terminal: end of input (Ctrl-D) is no, exit 3, the diagnosis saved" \
	'[[ $rc == 3 && $calls == 0 && $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]] &&
		grep -q "Stopped by the loop check." "$stub/out.log" && no_session'
run --force-round
expect "loop stop: --force-round runs the round" '[[ $rc == 0 && $calls == 2 && $(jq -r ".forced, .round, .loop.decision" <<<"$record" | paste -sd, -) == "true,5,stop" ]]'
expect "loop stop: a forced round shows the progress line, not the loop line" '[[ $body == *"### Round 5 · since round 4"*"loop: ready"* && $body != *"**Loop:**"* && $body != *"**Next:**"* ]]'
comment_by dave User >"$stub/rest-comments.json"
run
expect "loop stop: a comment by another person lifts it" '[[ $rc == 0 && $calls == 2 && $(jq -r ".loop.decision" <<<"$record") == warn ]]'
echo '[]' >"$stub/rest-comments.json"
rounds_with 9 12 8 10 | jq -c '. + [{user: {login: "dave", type: "User"}, state: "COMMENTED", commit_id: "h4",
	submitted_at: "2026-02-01T00:00:00Z", body: "Why does this post\n<!-- gh-pr-review generated -->\nin the body?"}]' \
	>"$stub/rest-reviews.json"
run
expect "loop stop: a human review quoting the marker is not a round, and lifts it" \
	'[[ $rc == 0 && $calls == 2 && $(jq -r ".round, .loop.decision" <<<"$record" | paste -sd, -) == "5,warn" ]]'
rounds_with 9 12 8 10 >"$stub/rest-reviews.json"
comment_by bob User >"$stub/rest-comments.json"
run
expect "loop stop: the PR author's comment does not lift it" '[[ $rc == 3 && $calls == 0 ]]'
comment_by ci-helper Bot >"$stub/rest-comments.json"
run
expect "loop stop: a bot's comment does not lift it" '[[ $rc == 3 && $calls == 0 ]]'
echo 'not json' >"$stub/rest-comments.json"
run
expect "loop stop: unreadable comments keep the stop, with a warning" '[[ $rc == 3 && $calls == 0 ]] && grep -q "could not read the PR" "$stub/out.log"'
echo '[]' >"$stub/rest-comments.json"
old_umask=$(umask)
umask 022
run --check
umask "$old_umask"
expect "--check: stop exits 3 without clone or pi" '[[ $rc == 3 && $calls == 0 ]] && no_session && grep -q "Loop check for round 5: stop" "$stub/out.log"'
expect "--check: a stop writes loop-check.md" '[[ $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]]'
expect "--check: under umask 022, the PR folder it makes is 0700" '[[ $(mode "$(prdir)") == drwx------ ]]'

(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --check --json >"$stub/check.json" 2>/dev/null) && rc=0 || rc=$?
expect "--check --json: stdout is the decision JSON only" '[[ $rc == 3 && $(jq -r ".decision, .label, .next_round" "$stub/check.json" | paste -sd, -) == "stop,churning,5" ]]'

setup $'**Approach:** Sound' "$clean"
rounds_with 9 12 8 >"$stub/rest-reviews.json"
run
expect "loop warn: the round runs" '[[ $rc == 0 && $calls == 2 ]]'
expect "loop warn: the progress line comes right after the markers" '[[ $(sed -n 3p <<<"$body") == "### Round 4 · since round 3" && $body != *"**Loop:**"* ]]'
expect "loop warn: the decision still comes from Ready to merge" '[[ $flag == --approve ]]'
run --check
expect "--check: warn exits 0, no model call, no loop-check.md" '[[ $rc == 0 && $calls == 0 && ! -e $(prdir)/loop-check.md ]]'

setup $'**Approach:** Sound' "$clean"
rounds_with 2 >"$stub/rest-reviews.json"
jq '.[0].commit_id = "head1" | .[0].body |= sub("\"head_sha\":\"h1\""; "\"head_sha\":\"head1\"")' "$stub/rest-reviews.json" >"$stub/r.json"
mv "$stub/r.json" "$stub/rest-reviews.json"
run
expect "no new commits: exit 5, no clone" '[[ $rc == 5 && $calls == 0 ]] && no_session'
run --check
expect "--check: no new commits exits 5" '[[ $rc == 5 ]]'
run_tty "anyway?" n
expect "no new commits, in a terminal: asks, and no exits 5" \
	'[[ $rc == 5 && $calls == 0 ]] && grep -q "Run round 2 anyway? \[y/N\]" "$stub/out.log" && no_session'
run_tty "anyway?" y "Post as review" ""
expect "no new commits, in a terminal: yes runs the round, marked forced" \
	'[[ $rc == 0 && $calls == 2 && $(jq -r ".round, .forced" <<<"$record" | paste -sd, -) == "2,true" ]]'
run --force-round
expect "no new commits: --force-round runs" '[[ $rc == 0 && $calls == 2 && $(jq -r ".forced" <<<"$record") == true ]]'

# The last round on this head was a Rethink: the code was never reviewed.
setup 'unused' "$clean"
jq -n '[{schema: 1, round: 1, head_sha: "head1", approach: "rethink", code_review: false,
	counts: {open_blocking: null}}] | map({user: {login: "ann", type: "User"}, commit_id: "head1",
	submitted_at: "2026-01-01T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + tojson + " -->\nx")})' \
	>"$stub/rest-reviews.json"
run --skip-approach
expect "after a Rethink on this head: --skip-approach runs the code review" \
	'[[ $rc == 0 && $calls == 1 && $(jq -r ".round, .forced" <<<"$record" | paste -sd, -) == "2,false" ]]'
run --skip-approach --check
expect "after a Rethink on this head: --skip-approach --check exits 0" '[[ $rc == 0 && $calls == 0 ]]'
run
expect "after a Rethink on this head: a full run has nothing new" '[[ $rc == 5 && $calls == 0 ]]'

# Overlapping runs: round 2, by ann, lands while this review runs. This one never posts on top of it.
overlap() {
	setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"severity":"minor","title":"nit"}]\n```'
	rounds_with 2 >"$stub/rest-reviews.json"
	rounds_with 2 3 | jq -c '.[1].user.login = "ann" | .[1].body |= sub("\"findings\":\\[\\]"; "\"findings\":[{\"id\":\"F5\"}]")' \
		>"$stub/reviews.after"
}
overlap
run
expect "overlap, -y: nothing posted, exit 6, session kept" \
	'[[ $rc == 6 && -z $flag && $(jq -r .preview <<<"$record") == true ]] && grep -q "round 2 by ann" "$stub/out.log"'
expect "overlap, -y: the run keeps its run-<time>/ folder, and releases the lock" \
	'[[ $(runs) =~ ^run-[0-9]{8}T[0-9]{6}$ && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'
overlap
run_tty "Post as review" ""
expect "overlap, in a terminal: no prompt, nothing posted, exit 6" \
	'[[ $rc == 6 && -z $flag ]] && grep -q "round 2 by ann" "$stub/out.log" && ! grep -q "Post anyway" "$stub/out.log"'

# Same count, other rounds: review 10 was the history; at the recheck its generated header is edited out and review 11,
# a new round by ann, is there. One round then, one round now, but not the same one.
setup $'**Approach:** Sound' "$clean"
rounds_with 2 | jq -c '.[0].id = 10' >"$stub/rest-reviews.json"
jq -c '.[0].body |= sub("^<!-- gh-pr-review generated -->\n"; "") | . + [{id: 11, user: {login: "ann", type: "User"},
	state: "COMMENTED", commit_id: "h1", submitted_at: "2026-01-05T00:00:00Z",
	body: "<!-- gh-pr-review generated -->\n**Ready to merge?** No"}]' "$stub/rest-reviews.json" >"$stub/reviews.after"
run
expect "overlap, same count but another round: nothing posted, exit 6, the new round named" \
	'[[ $rc == 6 && -z $flag && $(jq -r .preview <<<"$record") == true ]] && grep -q "round 1 by ann" "$stub/out.log"'
rounds_with 2 | jq -c '.[0].id = 10' >"$stub/rest-reviews.json"
jq -c '.[0].body |= sub("^<!-- gh-pr-review generated -->\n"; "")' "$stub/rest-reviews.json" >"$stub/reviews.after"
run
expect "overlap, a round that is no longer one: nothing posted, exit 6" \
	'[[ $rc == 6 && -z $flag ]] && grep -q "rounds changed while this review ran" "$stub/out.log"'

# Only trusted reviews are rounds: an owner's, member's or collaborator's, or this account's.
untrusted() { # login association commit -> one generated review
	jq -n --arg login "$1" --arg assoc "$2" --arg commit "$3" '[{id: 7, user: {login: $login, type: "User"},
		author_association: $assoc, state: "COMMENTED", commit_id: $commit, submitted_at: "2026-01-05T00:00:00Z",
		body: "<!-- gh-pr-review generated -->\n**Ready to merge?** No"}]'
}
setup $'**Approach:** Sound' "$clean"
untrusted eve CONTRIBUTOR head1 >"$stub/rest-reviews.json"
run --check
expect "trust: an outsider's generated review on this head is not a round: --check runs, and names it" \
	'[[ $rc == 0 ]] && grep -q "Loop check for round 1: run" "$stub/out.log" &&
		[[ $(grep -c "ignored: 1 generated review by @eve (not a member or collaborator of the repo)" "$stub/out.log") == 1 ]]'
run
expect "trust: an outsider's generated review on this head: the review runs as round 1 and is posted" \
	'[[ $rc == 0 && $calls == 2 && $flag == --approve && $(jq -r .round <<<"$record") == 1 ]] &&
		[[ $(grep -c "ignored: 1 generated review by @eve" "$stub/out.log") == 1 ]]'
untrusted me CONTRIBUTOR head1 >"$stub/rest-reviews.json"
run
expect "trust: this account's review counts where it is only a contributor: nothing new" '[[ $rc == 5 && $calls == 0 ]]'
# This account's login can't be read: its own rounds would be missed, so nothing runs. A review run reads it once, at
# the preflight, on the PR's host: a failure stops the run there.
echo 1 >"$stub/user.fail"
run --check
expect "trust: the login read fails: --check exits 1 at the preflight and says why" \
	'[[ $rc == 1 && $calls == 0 ]] && no_session && grep -qF "gh not authenticated" "$stub/out.log" &&
		! grep -q "Loop check" "$stub/out.log"'
echo 1 >"$stub/user.fail"
run
expect "trust: the login read fails: the review exits 1 at the preflight, with no clone and no model call" \
	'[[ $rc == 1 && $calls == 0 && -z $flag ]] && no_session && grep -qF "gh not authenticated" "$stub/out.log" &&
		[[ $(grep -c "api --hostname github.com user" "$stub/gh.calls") == 1 ]]'
# rounds reads it with one retry.
login_error="could not read the account running the tool, so the round history can't be checked; check gh auth and"
login_error+=" network"
echo 1 >"$stub/user.fail"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 >"$stub/out.log" 2>&1) && rc=0 || rc=$?
expect "trust: the login read fails once: rounds' retry reads it" \
	'[[ $rc == 0 ]] && ! grep -qF "$login_error" "$stub/out.log"'
echo 2 >"$stub/user.fail"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 >"$stub/out.log" 2>&1) && rc=0 || rc=$?
expect "trust: the login read fails twice: rounds exits 1 and says why" \
	'[[ $rc == 1 ]] && grep -qF "$login_error" "$stub/out.log" && ! grep -q "^next round" "$stub/out.log"'
rm -f "$stub/user.fail"
untrusted eve NONE head1 | jq '.[0].user.login = "eve2"' >"$stub/reviews.after"
echo '[]' >"$stub/rest-reviews.json"
run
expect "trust: an outsider's generated review during the review is no overlap: posted" '[[ $rc == 0 && $flag == --approve ]]'

# The history can't be read again before posting: one retry, then nothing is posted.
setup $'**Approach:** Sound' "$clean"
echo 1 >"$stub/reviews.fail.after"
run
expect "final history read fails once: the retry reads it, and the review is posted" '[[ $rc == 0 && $flag == --approve ]]'
echo 2 >"$stub/reviews.fail.after"
run
expect "final history read fails twice: exit 1, nothing posted, the session kept" \
	'[[ $rc == 1 && -z $flag && $(jq -r .preview <<<"$record") == true ]] &&
		grep -q "history could not be verified; nothing was posted" "$stub/out.log" && ! grep -q "exit 6" "$stub/out.log"'
echo 2 >"$stub/reviews.fail.after"
run_tty "Post as review" ""
expect "final history read fails twice, in a terminal: exit 1, nothing posted" '[[ $rc == 1 && -z $flag ]]'

# The history is read again, but rebuilding a round from it fails (the reconciling jq): that is a failed read too.
setup $'**Approach:** Sound' "$clean"
rounds_with 2 >"$stub/rest-reviews.json"
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
if [[ -f "$stub/jq.fail" ]]; then for a in "\$@"; do [[ "\$a" == *'reconcile_record('* ]] && exit 5; done; fi
exec "$(command -v jq)" "\$@"
S
chmod +x "$stub/bin/jq"
touch "$stub/jq.fail.after"
run
expect "final history read cannot rebuild a round: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag && $(jq -r .preview <<<"$record") == true ]] &&
		grep -q "history could not be verified; nothing was posted" "$stub/out.log"'

setup $'**Approach:** Sound' "$clean"
run
expect "first round: round 1, no loop line" '[[ $rc == 0 && $(jq -r ".round, .loop.decision, .forced" <<<"$record" | paste -sd, -) == "1,run,false" && $body != *"**Loop:**"* ]]'
run --check
expect "--check: no rounds yet exits 0" '[[ $rc == 0 ]]'
run --json
expect "--json without --check: fails" '[[ $rc == 1 && $calls == 0 ]]'
