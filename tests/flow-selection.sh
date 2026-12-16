#!/usr/bin/env bash
# Tests the flow runner's CLI and its source-only scenario files without running a review.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
runner="$root/tests/flow.sh"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

fail() {
	printf 'FAIL %s\n' "$1" >&2
	exit 1
}

groups=$("$BASH" "$runner" --list)
files=$(
	for scenario in "$root"/tests/lib/flow-*.sh; do
		[[ -f $scenario ]] || continue
		name=${scenario##*/flow-}
		printf '%s\n' "${name%.sh}"
	done
)
[[ -n $files && $(LC_ALL=C sort <<<"$groups") == "$(LC_ALL=C sort <<<"$files")" ]] ||
	fail '--list must include each scenario file exactly once'
echo 'ok   flow --list: every scenario file exactly once'

out=$("$BASH" "$runner" --help)
[[ $out == Usage:* && $out == *'With no arguments, run all groups.'* ]] || fail 'missing flow usage'
echo 'ok   flow --help: explains the full run'

bad_args() {
	local rc=0 out
	out=$("$BASH" "$runner" "$@" 2>&1) || rc=$?
	[[ $rc == 2 && $out == *'Usage: bash tests/flow.sh'* ]] || fail "wrong result for arguments: $* ($rc) $out"
}
bad_args 'not-a-group'
bad_args '../doctor'
bad_args ''
bad_args doctor smoke
echo 'ok   flow: invalid arguments return a usage error'

# If a guard regresses, do not let the scenario use any caller credentials, paths or commands.
# Let doctor use rm on the fake config so the sentinel also covers the original regression.
config="$t/config/gh-pr-review"
mkdir -p "$config" "$t/stub/home/.config/gh-pr-review" "$t/bin"
echo keep >"$config/sentinel"
echo keep >"$t/stub/home/.config/gh-pr-review/sentinel"
for scenario in "$root"/tests/lib/flow-*.sh; do
	p="$t/bin"
	[[ ${scenario##*/} != flow-doctor.sh ]] || p="$PATH"
	rc=0
	out=$(env -i HOME="$t/stub/home" XDG_CONFIG_HOME="$t/config" PATH="$p" TMPDIR="$t" \
		stubs="$t" stub="$t/stub" "$BASH" "$scenario" 2>&1) || rc=$?
	[[ $rc == 2 && $out == 'Run this scenario through tests/flow.sh.' ]] ||
		fail "${scenario##*/} did not refuse direct execution ($rc): $out"
done
[[ -f $config/sentinel && -f $t/stub/home/.config/gh-pr-review/sentinel ]] || fail 'a config sentinel was removed'
echo 'ok   flow scenarios: direct invocation is refused and config is untouched'
