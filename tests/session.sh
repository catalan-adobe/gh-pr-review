#!/usr/bin/env bash
# `gh pr-review session <PR-URL> -- <program>`: a program in the PR's review worktree under the PR's lock and the
# clone's lock for the PR, with real git on a local clone and its review worktree. It holds both locks while the
# program runs (another run's lock_take sees a live holder), releases them however the program ends (an exit code, a
# kill, ctrl+c), refuses a worktree that is gone or not the tool's, and a PR whose lock a run holds, and exits with the
# program's status. HOME, the state folder, the global and the system git config are isolated from the user's.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# SC2034 and SC2329: the variables and no_locks are used inside expect's eval.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
tmp=$(cd -P "$tmp" && pwd -P)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$tmp"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG \
	GIT_CONFIG_PARAMETERS GIT_CEILING_DIRECTORIES XDG_STATE_HOME
mkdir -p "$tmp/home"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/home/.config" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig"
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
export GIT_TERMINAL_PROMPT=0 GH_PR_REVIEW_STATE="$tmp/state"

url=https://h/o/r/pull/1
clone="$tmp/clone"
wt="$clone.reviews/h/o/r/feature/1"
state="$tmp/state/h/o/r/1"
pr_lock="$state/lock"
clone_lock="$clone.reviews/.locks/h/o/r/1"
out='' err='' rc=0

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n%s\n' "$out" "$err" | sed 's/^/     | /'
		fail=1
	fi
}

session() { # args... -> out, err, rc
	out=$(bash "$root/gh-pr-review" session "$@" 2>"$tmp/err") && rc=0 || rc=$?
	err=$(cat "$tmp/err")
}

# Waits up to 10 s for the file <path>, then prints it.
wait_file() { # <path>
	local n=0
	while [[ ! -s "$1" ]]; do
		n=$((n + 1))
		[[ $n -lt 500 ]] || return 1
		sleep 0.02
	done
	cat "$1"
}

# lock_take, as another run would take <lock> (no wait): its error, or "taken".
other_run() { # <lock>
	bash -c 'source "$1/lib/state.sh"; if lock_take "$2" "review of this PR" 2>&1; then lock_release "$2"; echo taken; fi' \
		_ "$root" "$1"
}

no_locks() { [[ ! -e "$pr_lock" && ! -e "$clone_lock" ]]; }

# The clone, its review worktree where a run makes it, and the PR's pr.json naming both.
git init --quiet -b main "$clone"
echo one >"$clone/a.txt"
git -C "$clone" add -A
git -C "$clone" commit --quiet -m one
mkdir -p "$clone.reviews" && chmod 700 "$clone.reviews"
git -C "$clone" worktree add --quiet --detach "$wt"

session
expect "no URL: the usage, 125" '[[ $rc == 125 && $err == "Usage: gh pr-review session"* ]]'
session "$url"
expect "no program: the usage, 125" '[[ $rc == 125 && $err == "Usage: gh pr-review session"* ]]'
session "$url" -- true
expect "no pr.json: refused, 125" \
	'[[ $rc == 125 && $err == "Error: no review worktree of o/r#1 here: no round or preview of it ran on this machine" ]]'

mkdir -p "$state"
printf '{"clone": "%s", "worktree": "%s"}\n' "$clone" "$wt" >"$state/pr.json"
session "$url" -- sh -c 'pwd -P; echo "$1"; exit 7' sh "it's one arg"
expect "the program runs in the worktree, with its arguments, and its exit code is the session's" \
	'[[ $rc == 7 && $out == "$wt"$'"'"'\n'"'"'"it'"'"'s one arg" && -z $err ]]'
expect "the locks are released after" 'no_locks'
session "$url" -- cmd_session "$url" -- true
expect "a function of the script's is no program: 127" '[[ $rc == 127 ]] && no_locks'

# While the program runs, the session holds both locks: a round or preview is refused, by either.
bash "$root/gh-pr-review" session "$url" -- sh -c 'echo $$ >"$1/prog"; exec sleep 30' sh "$tmp" 2>"$tmp/err" &
pid=$!
prog=$(wait_file "$tmp/prog")
out=$(other_run "$pr_lock")
expect "while it runs: another run is refused the PR's lock, held by the session" \
	'[[ $out == "Error: another review of this PR is running (pid $pid). Lock: $pr_lock" ]]'
out=$(other_run "$clone_lock")
expect "while it runs: and the clone's lock for the PR" \
	'[[ $out == "Error: another review of this PR is running (pid $pid). Lock: $clone_lock" ]]'
kill -KILL "$prog"
wait "$pid" && rc=0 || rc=$?
expect "the program killed: the session exits 128+9, and releases both locks" '[[ $rc == 137 ]] && no_locks'
out=$(other_run "$pr_lock")
expect "then a run takes the lock" '[[ $out == taken ]]'

# ctrl+c: SIGINT to the session's process group (its own, as the dashboard starts it). The program ends; the session
# cleans up after it.
rm -f "$tmp/prog"
set -m
bash "$root/gh-pr-review" session "$url" -- sh -c 'echo $$ >"$1/prog"; exec sleep 30' sh "$tmp" 2>"$tmp/err" &
pid=$!
set +m
prog=$(wait_file "$tmp/prog")
kill -INT -- "-$pid"
wait "$pid" && rc=0 || rc=$?
expect "ctrl+c: the program ends (130), and the locks are released" '[[ $rc == 130 ]] && no_locks'
expect "ctrl+c: the program is gone" '! kill -0 "$prog" 2>/dev/null'
# ctrl+\ (SIGQUIT), which a shell left to its default action would die of at once, its EXIT trap not run.
rm -f "$tmp/prog"
set -m
bash "$root/gh-pr-review" session "$url" -- sh -c 'echo $$ >"$1/prog"; ulimit -c 0; exec sleep 30' sh "$tmp" \
	2>"$tmp/err" &
pid=$!
set +m
prog=$(wait_file "$tmp/prog")
kill -QUIT -- "-$pid"
wait "$pid" && rc=0 || rc=$?
expect "ctrl+\\: the program ends (131), and the locks are released" '[[ $rc == 131 ]] && no_locks'
# A program that takes its time on ctrl+c: the session waits for it, the locks held meanwhile.
rm -f "$tmp/prog"
set -m
bash "$root/gh-pr-review" session "$url" -- sh -c \
	'trap "echo int >\"\$1/int\"; sleep 0.5; exit 3" INT; echo $$ >"$1/prog"; while :; do sleep 0.05; done' sh "$tmp" \
	2>"$tmp/err" &
pid=$!
set +m
wait_file "$tmp/prog" >/dev/null
kill -INT -- "-$pid"
wait_file "$tmp/int" >/dev/null
out=$(other_run "$pr_lock")
expect "ctrl+c caught by the program: the session goes on, and holds the lock" \
	'[[ $out == "Error: another review of this PR is running (pid $pid)."* ]]'
wait "$pid" && rc=0 || rc=$?
expect "then the program's exit code, the locks released" '[[ $rc == 3 ]] && no_locks'

# A run holds the PR's lock: refused, the program not run, the lock left as it is.
mkdir "$pr_lock"
sleep 30 &
holder=$!
echo "$holder" >"$pr_lock/pid"
session "$url" --error-file "$tmp/why" -- touch "$tmp/ran"
expect "a run holds the lock: refused (125), the reason in the error file, the program not run" \
	'[[ $rc == 125 && ! -e $tmp/ran && -z $err &&
		$(cat "$tmp/why") == "Error: another review of this PR is running (pid $holder). Lock: $pr_lock" ]]'
expect "and the run's lock is left" '[[ $(cat "$pr_lock/pid") == "$holder" && ! -e $clone_lock ]]'
kill "$holder"
wait "$holder" 2>/dev/null || true
rm -rf "$pr_lock"
session "$url" --error-file "$tmp/why" -- true
expect "a session that starts: the error file is emptied" '[[ $rc == 0 && -e $tmp/why && ! -s $tmp/why ]]'

# The worktree gone, or not a worktree of the clone's: refused, the locks released.
printf '{"clone": "%s", "worktree": "%s"}\n' "$clone" "$tmp" >"$state/pr.json"
session "$url" -- touch "$tmp/ran"
expect "a worktree that is not the clone's: refused" \
	'[[ $rc == 125 && ! -e $tmp/ran && $err == "Error: the review worktree of o/r#1, $tmp, is gone or no longer the tool"* ]] && no_locks'
printf '{"clone": "%s", "worktree": "%s"}\n' "$clone" "$wt" >"$state/pr.json"
rm -rf "$wt"
session "$url" -- touch "$tmp/ran"
expect "a worktree that is gone: refused" \
	'[[ $rc == 125 && ! -e $tmp/ran && $err == "Error: the review worktree of o/r#1, $wt, is gone"* ]] && no_locks'

finished=true
exit "$fail"
