#!/usr/bin/env bash
# Checks .github/dash-version-guard.sh (CI's check that a change to the dashboard's build bumps its version),
# .github/dash-release-check.sh (the release workflow's: a tag of that version built from other sources fails) and
# dash_cargo_version (lib/dash.sh) with real git in a temp repo: each case commits a change on a branch from main and
# runs the guard on main and the branch, or the check on a commit with or without a tag.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out and rc.
# shellcheck disable=SC2016,SC2034
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
source "$root/lib/dash.sh"
t=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$t"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
t=$(cd "$t" && pwd -P)
# Git settings from this test only.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
	GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT
export HOME="$t/home" GIT_CONFIG_GLOBAL="$t/home/.gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME"
fail=0
out="" err="" rc=0

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n' "$out" | sed 's/^/     | /'
		fail=1
	fi
}

# dash_cargo_version: [package]'s version only.
out=$(dash_cargo_version <"$root/dash/Cargo.toml") && rc=0 || rc=$?
expect "version: this checkout's dash/Cargo.toml has one" '[[ $rc == 0 && $out =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]'
out=$(printf '[package]\nname = "x"\nversion = "1.2.3-rc.1"\n[dependencies]\ny = "4"\n' | dash_cargo_version) &&
	rc=0 || rc=$?
expect "version: [package]'s" '[[ $rc == 0 && $out == 1.2.3-rc.1 ]]'
out=$(printf '[package]\nname = "x"\nversion="0.3.0"' | dash_cargo_version) && rc=0 || rc=$?
expect "version: without spaces or a last newline" '[[ $rc == 0 && $out == 0.3.0 ]]'
out=$(printf '[package]\nname = "x"\n[dependencies.y]\nversion = "4"\n' | dash_cargo_version) && rc=0 || rc=$?
expect "version: none in [package], another table's is not it" '[[ $rc == 1 && -z $out ]]'
out=$(printf '' | dash_cargo_version) && rc=0 || rc=$?
expect "version: an empty file has none" '[[ $rc == 1 && -z $out ]]'

# The repo: main has a dashboard at 0.2.0.
repo="$t/repo"
git init -q -b main "$repo"
cd "$repo"
mkdir -p dash/src dash/tests
cat >dash/Cargo.toml <<'T'
[package]
name = "gh-pr-review-dash"
version = "0.2.0"
edition = "2024"

[dependencies]
serde = "1"
T
printf 'version = 3\n[[package]]\nname = "gh-pr-review-dash"\nversion = "0.2.0"\n' >dash/Cargo.lock
echo 'fn main() {}' >dash/src/main.rs
echo '# dash' >dash/README.md
echo '#[test] fn t() {}' >dash/tests/t.rs
echo 'echo hi' >gh-pr-review
git add -A && git commit -qm base

# Runs the guard on main and a branch where <change> (a shell command) is committed.
case_on() { # <branch> <change>
	git checkout -q -b "$1" main
	eval "$2"
	git add -A && git commit -qm "$1"
	out=$(bash "$root/.github/dash-version-guard.sh" main "$1" 2>&1) && rc=0 || rc=$?
	git checkout -q main
}
bump='sed -i.bak "s/^version = \"0.2.0\"/version = \"0.3.0\"/" dash/Cargo.toml dash/Cargo.lock && rm dash/*.bak'

case_on src 'echo "// x" >>dash/src/main.rs'
expect "guard: dash/src changed, same version: fails, names the file and the fix" \
	'[[ $rc == 1 && $out == *"keeps its version, 0.2.0"* && $out == *"  dash/src/main.rs"* &&
		$out == *"Bump version in dash/Cargo.toml"* ]]'
case_on src-bumped 'echo "// x" >>dash/src/main.rs; '"$bump"
expect "guard: dash/src changed and the version bumped: passes" \
	'[[ $rc == 0 && $out == *"0.2.0 -> 0.3.0"* && $out == *dash-v0.3.0* ]]'
case_on new-file 'echo "pub fn f() {}" >dash/src/lib.rs'
expect "guard: a new file in dash/src, same version: fails" '[[ $rc == 1 && $out == *"  dash/src/lib.rs"* ]]'
case_on readme 'echo more >>dash/README.md'
expect "guard: dash/README.md only: passes, no bump needed" '[[ $rc == 0 && $out == *"no version bump needed"* ]]'
case_on tests 'echo "// y" >>dash/tests/t.rs; echo "echo ho" >gh-pr-review'
expect "guard: dash/tests and files outside dash/ only: passes" '[[ $rc == 0 && $out == *"no version bump needed"* ]]'
case_on lock 'echo "# x" >>dash/Cargo.lock'
expect "guard: dash/Cargo.lock changed, same version: fails" '[[ $rc == 1 && $out == *"  dash/Cargo.lock"* ]]'
case_on dep 'sed -i.bak "s/^serde = \"1\"/serde = \"1.0.2\"/" dash/Cargo.toml && rm dash/Cargo.toml.bak'
expect "guard: a dependency in dash/Cargo.toml changed, same version: fails" \
	'[[ $rc == 1 && $out == *"  dash/Cargo.toml"* ]]'
case_on dep-table 'printf "\n[dependencies.y]\nversion = \"4\"\n" >>dash/Cargo.toml'
expect "guard: a version line in another table is a change: fails" '[[ $rc == 1 && $out == *"  dash/Cargo.toml"* ]]'
case_on bump-only "$bump"
expect "guard: the version alone bumped (Cargo.toml and Cargo.lock): passes" '[[ $rc == 0 && $out == *"0.2.0 -> 0.3.0"* ]]'
case_on no-version 'echo "// x" >>dash/src/main.rs; sed -i.bak "/^version = /d" dash/Cargo.toml && rm dash/Cargo.toml.bak'
expect "guard: dash/Cargo.toml without a version: fails, says so" \
	'[[ $rc == 1 && $out == *"dash/Cargo.toml has no [package] version"* ]]'
case_on removed 'git rm -rq dash'
expect "guard: dash/ removed: passes, nothing to compare" '[[ $rc == 0 && $out == *"no version to compare"* ]]'
out=$(bash "$root/.github/dash-version-guard.sh" main 2>&1) && rc=0 || rc=$?
expect "guard: one revision: usage, exit 2" '[[ $rc == 2 && $out == *"Usage:"* ]]'

# .github/dash-release-check.sh: build=… on stdout (out), messages on stderr (err).
check() { # <version> <commit>
	out=$(bash "$root/.github/dash-release-check.sh" "$@" 2>"$t/err") && rc=0 || rc=$?
	err=$(cat "$t/err")
}
commit_on() { # <branch> <change>: commits <change> on <branch> (created from main when new); main stays checked out
	git checkout -q "$1" 2>/dev/null || git checkout -q -b "$1" main
	eval "$2"
	git add -A && git commit -qm "$1"
	git checkout -q main
}
check 0.2.0 main
expect "release check: no tag: build" '[[ $rc == 0 && $out == build=true && $err == *"dash-v0.2.0 does not exist yet"* ]]'
git tag dash-v0.2.0 main
check 0.2.0 main
expect "release check: the tag at this commit: no build" \
	'[[ $rc == 0 && $out == build=false && $err == *"dash-v0.2.0 exists, built from the same sources"* ]]'
commit_on docs 'echo more >>dash/README.md; echo "// y" >>dash/tests/t.rs; echo "echo ho" >gh-pr-review'
check 0.2.0 docs
expect "release check: the tag at an earlier commit, no build input changed since: no build" \
	'[[ $rc == 0 && $out == build=false ]]'
git tag -a -m v dash-v0.2.1 main
check 0.2.1 docs
expect "release check: an annotated tag: its commit" '[[ $rc == 0 && $out == build=false ]]'
# Two PRs bump 0.2.0 to 0.3.0 from the same main; the first merges and is released, then the second.
commit_on first 'echo "// first" >>dash/src/main.rs; '"$bump"
commit_on second 'echo "pub fn second() {}" >dash/src/second.rs; '"$bump"
git merge -q --no-edit first
git tag dash-v0.3.0 HEAD
git merge -q --no-edit second
check 0.3.0 HEAD
expect "release check: two PRs to the same version, the second merged after the first's release: fails, says so" \
	'[[ $rc == 1 && -z $out && $err == *"dash-v0.3.0 exists but was built from different sources: bump dash/Cargo.toml"* &&
		$err == *"  dash/src/second.rs"* && $err != *main.rs* ]]'
commit_on dep2 'sed -i.bak "s/^serde = \"1\"/serde = \"1.0.2\"/" dash/Cargo.toml && rm dash/Cargo.toml.bak'
check 0.2.0 dep2
expect "release check: dash/Cargo.toml changed other than its version: fails" \
	'[[ $rc == 1 && $err == *"  dash/Cargo.toml"* ]]'
check 0.2.0
expect "release check: one argument: usage, exit 2" '[[ $rc == 2 && $err == *"Usage:"* ]]'

finished=true
exit "$fail"
