#!/usr/bin/env bash
# `gh pr-review delta <PR-URL>`: what changed since the last round, from the refs the PR's clone keeps, with real git on
# local repos. It reads only: no fetch (every https://h/ URL points at a folder that does not exist, and a git wrapper
# logs the commands), no object written into the clone. HOME, XDG_CONFIG_HOME, the state folder, the global and the
# system git config are isolated from the user's.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# SC2034: rc, esc and before are read inside expect's eval.
# shellcheck disable=SC2016,SC2034
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$tmp"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG \
	GIT_CONFIG_PARAMETERS GIT_CEILING_DIRECTORIES XDG_STATE_HOME
mkdir -p "$tmp/home" "$tmp/bin"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/home/.config" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
export GIT_TERMINAL_PROMPT=0 GH_PR_REVIEW_STATE="$tmp/state"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$tmp/nowhere/.insteadOf" GIT_CONFIG_VALUE_0="https://h/"
# git, logged: the test checks that no fetch ran.
real_git=$(command -v git)
cat >"$tmp/bin/git" <<S
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/git.log"
exec "$real_git" "\$@"
S
chmod +x "$tmp/bin/git"

url=https://h/o/r/pull/1
refs=refs/pr-review/h/o/r/1
clone="$tmp/clone"
out='' err=''

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n%s\n' "$out" "$err" | sed 's/^/     | /'
		fail=1
	fi
}

run() { # args... -> out, err, rc
	: >"$tmp/git.log"
	out=$(PATH="$tmp/bin:$PATH" bash "$root/gh-pr-review" delta "$@" 2>"$tmp/err") && rc=0 || rc=$?
	err=$(cat "$tmp/err")
}

git_c() { git -C "$clone" "$@"; }

commit() { # <message> <file=content>...: writes the files in the clone's checkout, commits them, prints the commit
	local message=$1 pair
	shift
	for pair in "$@"; do printf '%s\n' "${pair#*=}" >"$clone/${pair%%=*}"; done
	git_c add -A
	git_c commit --quiet -m "$message"
	git_c rev-parse HEAD
}

objects() { find "$clone/.git/objects" -type f | LC_ALL=C sort; }

# The clone: main, and the PR's branch on it. The refs a run keeps: head and base as fetched, round-K and round-K-base.
git init --quiet -b main "$clone"
m1=$(commit m1 a.txt=one)
git_c checkout --quiet -b feature
f1=$(commit f1 b.txt=first)
git_c update-ref "$refs/round-1" "$f1"
git_c update-ref "$refs/round-1-base" "$m1"
f2=$(commit f2 b.txt=second c.txt=new)
git_c update-ref "$refs/head" "$f2"
git_c update-ref "$refs/base" "$m1"

run "$url"
expect "no pr.json: an error, nothing printed" \
	'[[ $rc == 1 && -z $out && $err == "Error: no clone of o/r#1 here"* ]]'

mkdir -p "$tmp/state/h/o/r/1"
printf '{"clone": "%s"}\n' "$clone" >"$tmp/state/h/o/r/1/pr.json"
run
expect "no URL: the usage" '[[ $rc == 1 && $err == "Usage: gh pr-review delta <PR-URL> [--color]" ]]'
run 1
expect "a bare number: the usage (it needs GitHub)" '[[ $rc == 1 && $err == Usage:* ]]'
run "$url" --bogus
expect "an unknown option" '[[ $rc == 1 && $err == "Unknown option for delta: --bogus" ]]'

run "$url"
expect "incremental: the header names the round and both heads" \
	'[[ $rc == 0 && $(sed -n 1p <<<"$out") == "Delta of o/r#1 since round 1: ${f1:0:12} -> ${f2:0:12}" ]]'
expect "incremental: the stat and the diff of the new commits only" \
	'grep -q "^incremental: " <<<"$out" && grep -q "c.txt | 1 +" <<<"$out" && grep -q "^-first" <<<"$out" &&
		grep -q "^+second" <<<"$out" && ! grep -q "a.txt" <<<"$out"'
esc=$(printf '\033')
expect "incremental: no color unless asked" '[[ $out != *"$esc"* ]]'
expect "no fetch" '[[ -s $tmp/git.log ]] && ! grep -q fetch "$tmp/git.log"'
run "$url" --color
expect "--color: git colors its output" '[[ $rc == 0 && $out == *"$esc["* ]]'

# The highest round counts, as a number: round-10 after round-2.
git_c update-ref "$refs/round-2" "$f1"
git_c update-ref "$refs/round-10" "$f2"
git_c update-ref "$refs/round-10-base" "$m1"
run "$url"
expect "the last round is the highest K; no new commits since" \
	'[[ $rc == 0 && $(sed -n 1p <<<"$out") == "Delta of o/r#1 since round 10: "* && $(sed -n 3p <<<"$out") == "No new commits since round 10." ]]'
git_c update-ref -d "$refs/round-2"
git_c update-ref -d "$refs/round-10"
git_c update-ref -d "$refs/round-10-base"

# The author merged main in since round 1: compared with round 1's head merged onto the new main, which leaves
# main's own change out. merge-tree writes a tree: not into the clone.
git_c checkout --quiet main
m2=$(commit m2 a.txt=two)
git_c checkout --quiet feature
git_c merge --quiet --no-edit main
f3=$(commit f3 d.txt=mine)
git_c update-ref "$refs/head" "$f3"
git_c update-ref "$refs/base" "$m2"
before=$(objects)
run "$url"
expect "a merged-in base: incremental from the merge, the base's change left out" \
	'[[ $rc == 0 ]] && grep -q "the base branch was merged in" <<<"$out" && grep -q "d.txt" <<<"$out" &&
		! grep -q "a.txt" <<<"$out"'
expect "a merged-in base: no object written into the clone" '[[ $(objects) == "$before" ]]'

# A rebase: a range-diff of the two ranges.
git_c checkout --quiet -b rebased main
commit r1 b.txt=first >/dev/null
r2=$(commit r2 b.txt=third)
git_c update-ref "$refs/head" "$r2"
run "$url"
expect "a rebase: a range-diff" \
	'[[ $rc == 0 && $(sed -n 1p <<<"$out") == *" -> ${r2:0:12}" ]] && grep -q "^rebased: " <<<"$out" &&
		grep -q "^-:  -------* > 2:  .* r2$" <<<"$out"'

# A clone with a caching text-conversion driver for its .txt files: a diff that honored it would write
# refs/notes/textconv/up into the clone, its commit in the temporary object folder, gone after. None of the comparisons
# (range-diff and its check, merge-tree and the diff of a merged-in base, the plain diff) uses the driver: the refs stay
# byte for byte, the clone stays whole, and the text is git's own, not the driver's.
git_c config diff.up.textconv 'tr a-z A-Z <'
git_c config diff.up.cachetextconv true
printf '*.txt diff=up\n' >"$clone/.gitattributes"
refs_before=$(git_c for-each-ref 2>&1)
run "$url"
expect "a textconv driver: the rebase's range-diff, without it" \
	'[[ $rc == 0 ]] && grep -q "^rebased: " <<<"$out" && grep -q "## b.txt (new) ##" <<<"$out" &&
		! grep -q "FIRST\|THIRD" <<<"$out"'
git_c update-ref "$refs/head" "$f3"
git_c update-ref "$refs/base" "$m2"
run "$url"
expect "a textconv driver: the merged-in base's diff, without it" \
	'[[ $rc == 0 ]] && grep -q "the base branch was merged in" <<<"$out" && grep -q "^+mine" <<<"$out" &&
		! grep -q "MINE" <<<"$out"'
git_c update-ref -d "$refs/round-1-base"
run "$url"
expect "a textconv driver: the plain diff, without it" \
	'[[ $rc == 0 ]] && grep -q "^A plain diff of the two heads" <<<"$out" && grep -q "^+mine" <<<"$out" &&
		! grep -q "MINE" <<<"$out"'
git_c update-ref "$refs/round-1-base" "$m1"
git_c update-ref "$refs/head" "$r2"
out=$(git_c for-each-ref 2>&1) || true
expect "a textconv driver: the clone's refs byte for byte as they were, no textconv notes" \
	'[[ "$out" == "$refs_before" && -z "$(git_c for-each-ref refs/notes/ 2>&1)" ]]'
out=$(git_c fsck --connectivity-only --no-progress 2>&1) && rc=0 || rc=$?
expect "a textconv driver: the clone is whole (fsck --connectivity-only)" '[[ $rc == 0 && -z $out ]]'
git_c config --unset diff.up.textconv
git_c config --unset diff.up.cachetextconv
# The same driver from an inherited `git -c` (GIT_CONFIG_PARAMETERS outranks GIT_CONFIG_COUNT): it is dropped too.
GIT_CONFIG_PARAMETERS="'diff.up.textconv'='tr a-z A-Z <' 'diff.up.cachetextconv'='true'" run "$url"
expect "an inherited git -c textconv driver: the rebase's range-diff, without it" \
	'[[ $rc == 0 ]] && grep -q "^rebased: " <<<"$out" && ! grep -q "FIRST\|THIRD" <<<"$out"'
out=$(git_c for-each-ref 2>&1) || true
expect "an inherited git -c textconv driver: the clone's refs byte for byte as they were, no textconv notes" \
	'[[ "$out" == "$refs_before" && -z "$(git_c for-each-ref refs/notes/ 2>&1)" ]]'
out=$(git_c fsck --connectivity-only --no-progress 2>&1) && rc=0 || rc=$?
expect "an inherited git -c textconv driver: the clone is whole (fsck --connectivity-only)" '[[ $rc == 0 && -z $out ]]'
rm -f "$clone/.gitattributes"

# No base for the round (refs from an older version): a plain diff of the heads, said so.
git_c update-ref -d "$refs/round-1-base"
run "$url"
expect "an unknown round base: a plain diff of the two heads, said so" \
	'[[ $rc == 0 ]] && grep -q "^A plain diff of the two heads" <<<"$out" && grep -q "^+third" <<<"$out"'

# No round ref, no head ref, no clone.
git_c update-ref -d "$refs/round-1"
run "$url"
expect "no round ref: an error that says so" \
	'[[ $rc == 1 && -z $out && $err == "Error: no round of o/r#1 was posted from this machine"* ]]'
git_c update-ref "$refs/round-1" "$f1"
git_c update-ref -d "$refs/head"
run "$url"
expect "no head ref: an error" '[[ $rc == 1 && $err == "Error: the refs of o/r#1 in $clone can"* ]]'
rm -rf "$clone"
run "$url"
expect "a clone that is gone: an error" '[[ $rc == 1 && $err == "Error: no clone of o/r#1 here"* ]]'

finished=true
exit "$fail"
