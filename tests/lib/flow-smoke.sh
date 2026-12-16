#!/usr/bin/env bash
# Two-pass review, posting, and the default model.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

setup $'### Approach\n**Approach:** Sound' "$clean"
run
expect "sound: two model calls" '[[ $calls == 2 ]]'
expect "sound: code prompt gets the approach notes" 'grep -q "Maintainer.s approach notes" "$stub/code-prompt.txt"'
expect "sound: code prompt points to the discussion" 'grep -q "context/pr-discussion.md" "$stub/code-prompt.txt"'
expect "sound: code prompt says not to re-raise settled points" 'grep -q "new evidence" "$stub/code-prompt.txt"'
expect "sound: posts approach then review" '[[ $body == *"**Approach:** Sound"*"**Ready to merge?** Yes"* ]]'
expect "sound: approves on bare yes" '[[ $flag == --approve ]]'
expect "sound: a review without a model override passes the default to pi" \
	'[[ $(sed -n "3p" "$stub/code-flags.txt") == "$default" ]]'
expect "sound: the reviewer's pi flags: its tools approved, not the shepherd's --no-tools" \
	'[[ $(tr "\n" " " <"$stub/code-flags.txt") == "--print --model "*" --no-context-files --no-skills --no-extensions --approve --thinking high --name pr-review #1 o/r " ]]'
