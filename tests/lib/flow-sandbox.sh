#!/usr/bin/env bash
# Real Git: changes in a fresh checkout and the pre-post safeguards.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

# The reviewer's sandbox, on real git: the clone comes from a local bare repo (url.<path>.insteadOf through
# GIT_CONFIG_COUNT), never the network. The stub git can't see a change, so this case runs without it.
setup $'**Approach:** Sound' "$clean"
rm "$stub/bin/git"
real_git_env
git init -q --bare "$stub/r.git"
git -C "$stub/r.git" symbolic-ref HEAD refs/heads/main
git init -q "$stub/src"
git -C "$stub/src" commit -q --allow-empty -m base
git -C "$stub/src" push -q "$stub/r.git" HEAD:refs/heads/main
echo x >"$stub/src/d.js"
git -C "$stub/src" add d.js
git -C "$stub/src" commit -q -m change
git -C "$stub/src" push -q "$stub/r.git" HEAD:refs/pull/1/head
git -C "$stub/src" rev-parse HEAD >"$stub/heads"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$stub/r.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r.git
echo "commit -q --allow-empty -m x" >"$stub/pi.evil"
run
expect "read-only reviewer: both passes get the read-only git" \
	'[[ $calls == 2 && $(grep -c "^git stash is not allowed in a read-only review$" "$stub/pi.git") == 2 ]] &&
		grep -q "^git checkout is not allowed in a read-only review$" "$stub/pi.git"'
expect "read-only reviewer: a commit past the wrapper exits 4, says what changed, posts nothing, keeps the session" \
	'[[ $rc == 4 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "^+HEAD" "$stub/out.log" && [[ -s $(echo "$(prdir)"/run-*/tripwire/review/after/worktree.txt) ]]'
rm "$stub/pi.git"
echo "branch side" >"$stub/pi.evil"
run
expect "read-only reviewer: a new branch in the clone only warns, and the review is posted" \
	'[[ $rc == 0 && -e "$stub/posted.json" ]] && grep -q "^Warning: the clone.s refs" "$stub/out.log" &&
		grep -q "refs/heads/side" "$stub/out.log"'
expect "read-only reviewer: the clone's warning is saved in the session" \
	'grep -q "^Warning: the clone.s refs" "$(prdir)"/round-*/warnings.txt &&
		grep -q "refs/heads/side" "$(prdir)"/round-*/warnings.txt'
rm "$stub/pi.git" "$stub/pi.evil"
# shellcheck disable=SC2016 # expanded by the script's bash
printf 'echo scratch >>d.js\n"$GH_PR_REVIEW_REAL_GIT" stash -q\n' >"$stub/pi.script"
run
expect "read-only reviewer: a stash entry made in the --fresh checkout, on its HEAD, exits 4 and posts nothing" \
	'[[ $rc == 4 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "stashed in the review worktree" "$stub/out.log"'
rm "$stub/pi.git" "$stub/pi.script"
echo "config status.showUntrackedFiles bogus" >"$stub/pi.evil"
run
expect "read-only reviewer: a checkout it leaves unreadable exits 4, says why, posts nothing" \
	'[[ $rc == 4 && $calls == 2 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "could not be read" "$stub/out.log" && grep -q "status failed" "$stub/out.log"'
rm "$stub/pi.evil"
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_1=status.showUntrackedFiles GIT_CONFIG_VALUE_1=bogus
run
expect "read-only reviewer: a checkout it can't read before the call: exit 4, no model call, nothing posted" \
	'[[ $rc == 4 && $calls == 0 && ! -e "$stub/posted.json" ]] && grep -q "could not be read" "$stub/out.log"'
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
