#!/usr/bin/env bash
# Checks the config file (lib/config.sh) and the state folder (lib/state.sh): paths, the lock, pr.json and the
# run folder's names. Everything lives in a temporary HOME.
# shellcheck disable=SC2016 # lock_in runs its single-quoted commands in the locked process
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
LIB_DIR="$root/lib"
# shellcheck source=lib/config.sh
source "$root/lib/config.sh"
# shellcheck source=lib/state.sh
source "$root/lib/state.sh"
# shellcheck source=lib/loop.sh
source "$root/lib/loop.sh"
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap '[[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

eq() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

tmp=$(mktemp -d)
export HOME="$tmp/home"
unset XDG_CONFIG_HOME XDG_STATE_HOME GH_PR_REVIEW_STATE

# ── config ──
eq "config: no file, the default" "$(config_get '.roots[0]' repos)" repos
mkdir -p "$HOME/.config/gh-pr-review"
echo '{"roots": ["src"], "stale_days": 7, "loop": {"min_rounds": 3}, "off": false, "editor": ""}' \
	>"$HOME/.config/gh-pr-review/config.json"
eq "config: a string" "$(config_get '.roots[0]' repos)" src
eq "config: a number" "$(config_get '.stale_days' 30)" "7"
eq "config: an object, compact" "$(config_get '.loop' '{}')" '{"min_rounds":3}'
eq "config: false is a value" "$(config_get '.off' true)" "false"
eq "config: a missing key, the default" "$(config_get '.clones' '{}')" "{}"
eq "config: an empty string, the default" "$(config_get '.editor' vi)" "vi"
export XDG_CONFIG_HOME="$tmp/xdg-config"
eq "config: XDG_CONFIG_HOME wins" "$(config_get '.stale_days' 30)" "30"
mkdir -p "$XDG_CONFIG_HOME/gh-pr-review"
echo '{"stale_days": ' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
got=$(config_get '.stale_days' 30 2>&1) && rc=0 || rc=$?
eq "config: an invalid file is an error that names it" "$rc $got" \
	"1 Error: invalid config file (not one JSON object): $XDG_CONFIG_HOME/gh-pr-review/config.json"
: >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
config_get '.stale_days' 30 >/dev/null 2>&1 && rc=0 || rc=$?
eq "config: an empty file is invalid" "$rc" 1
for bad in '["src"]' '"src"'; do
	echo "$bad" >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
	got=$(config_get '.stale_days' 30 2>&1) && rc=0 || rc=$?
	eq "config: $bad is an error that names the file" "$rc $got" \
		"1 Error: invalid config file (not one JSON object): $XDG_CONFIG_HOME/gh-pr-review/config.json"
done
unset XDG_CONFIG_HOME

# ── paths ──
eq "state_root: the default" "$(state_root)" "$HOME/.local/state/gh-pr-review"
eq "state_root: XDG_STATE_HOME" "$(XDG_STATE_HOME=/x/state state_root)" "/x/state/gh-pr-review"
# A relative XDG_STATE_HOME is invalid (XDG Base Directory spec): ignored, the default instead.
eq "state_root: a relative XDG_STATE_HOME is ignored" "$(XDG_STATE_HOME=./state state_root)" "$HOME/.local/state/gh-pr-review"
eq "state_root: a bare-name XDG_STATE_HOME is ignored" "$(XDG_STATE_HOME=state state_root)" "$HOME/.local/state/gh-pr-review"
eq "state_root: an empty XDG_STATE_HOME is ignored" "$(XDG_STATE_HOME='' state_root)" "$HOME/.local/state/gh-pr-review"
eq "state_root: GH_PR_REVIEW_STATE wins" "$(XDG_STATE_HOME=/x/state GH_PR_REVIEW_STATE=/y/prs state_root)" "/y/prs"
eq "state_root_pin: a relative GH_PR_REVIEW_STATE, against the current folder" \
	"$(cd "$tmp" && GH_PR_REVIEW_STATE=./st && state_root_pin && cd / && state_root)" "$tmp/st"
eq "state_root_pin: a bare name" "$(cd "$tmp" && GH_PR_REVIEW_STATE=st/x && state_root_pin && state_root)" "$tmp/st/x"
eq "state_root_pin: ." "$(cd "$tmp" && GH_PR_REVIEW_STATE=. && state_root_pin && state_root)" "$tmp"
# shellcheck disable=SC2030,SC2031 # each case sets it in its own subshell
eq "state_root_pin: an absolute one is left as it is" "$(GH_PR_REVIEW_STATE=/y/prs && state_root_pin && state_root)" /y/prs
# shellcheck disable=SC2030,SC2031 # each case sets it in its own subshell
eq "state_root_pin: unset, nothing set" "$(state_root_pin && echo "${GH_PR_REVIEW_STATE-unset}")" unset
eq "pr_state_dir" "$(pr_state_dir github.com o r 42)" "$HOME/.local/state/gh-pr-review/github.com/o/r/42"
eq "pr_state_dir: with GH_PR_REVIEW_STATE" "$(GH_PR_REVIEW_STATE=/y/prs pr_state_dir h o r 1)" "/y/prs/h/o/r/1"
eq "pr_state_dir: host, owner and repo lowercased" "$(pr_state_dir GitHub.com Owner Repo 7)" \
	"$(pr_state_dir github.com owner repo 7)"
eq "pr_state_dir: lowercase" "$(GH_PR_REVIEW_STATE=/y pr_state_dir H.X MyOrg My-Repo 7)" "/y/h.x/myorg/my-repo/7"
for bad in .. . '' a/b; do
	pr_state_dir github.com "$bad" r 1 >/dev/null 2>&1 && rc=0 || rc=$?
	eq "pr_state_dir: refuses the owner '$bad'" "$rc" 1
done

# ── the lock ──
PR_STATE_DIR=$(pr_state_dir github.com o r 42)
lock_in() { # runs pr_lock in a new process that then runs <command>; prints its output and status
	PR_STATE_DIR="$PR_STATE_DIR" bash -c 'set -euo pipefail; LIB_DIR="$1/lib"; source "$1/lib/state.sh"
		pr_lock; eval "$2"' _ "$root" "$1" 2>&1 && echo "rc=0" || echo "rc=$?"
}
got=$(lock_in 'cat "$PR_STATE_DIR/lock/pid"; echo "$$"')
eq "lock: taken, with its PID" "$(sed -n 1p <<<"$got")" "$(sed -n 2p <<<"$got")"
eq "lock: released on exit" "$([[ -e "$PR_STATE_DIR/lock" ]] && echo there || echo gone)" gone
lock_in 'exit 3' >/dev/null
eq "lock: released on a failing exit" "$([[ -e "$PR_STATE_DIR/lock" ]] && echo there || echo gone)" gone
sleep 30 &
live=$!
mkdir -p "$PR_STATE_DIR/lock"
echo "$live" >"$PR_STATE_DIR/lock/pid"
eq "lock: refused while the PID lives" "$(lock_in 'echo ran')" \
	"Error: another review of this PR is running (pid $live). Lock: $PR_STATE_DIR/lock
rc=1"
eq "lock: a refused run leaves the lock alone" "$(cat "$PR_STATE_DIR/lock/pid")" "$live"
kill "$live"
wait "$live" 2>/dev/null || true
got=$(lock_in 'echo "held by $(cat "$PR_STATE_DIR/lock/pid") = $$"')
eq "lock: taken over after the PID is gone" "$(sed -n 1p <<<"$got")" \
	"Note: taking over the lock of a run that is gone (pid $live): $PR_STATE_DIR/lock"
[[ "$(sed -n 2p <<<"$got")" =~ ^held\ by\ ([0-9]+)\ =\ ([0-9]+)$ && ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" ]] &&
	ok=yes || ok=no
eq "lock: the new run holds it" "$ok $(sed -n 3p <<<"$got")" "yes rc=0"
got=$(lock_in 'ls "$PR_STATE_DIR/lock"')
eq "lock: the pid file alone, no temp file left" "$got" "pid
rc=0"
# A lock folder without a pid file is no one's: the run that makes the pid file holds the lock.
mkdir -p "$PR_STATE_DIR/lock"
eq "lock: a folder without a pid file is claimed" "$(lock_in 'echo "ran $(cat "$PR_STATE_DIR/lock/pid") $$"' |
	sed -n 's/^ran \([0-9]*\) \1$/ran own/p;/^rc=/p' | paste -sd' ' -)" "ran own rc=0"
# A folder without a pid file that holds other files is not a lock (a PR's state folder that a clone lock path points
# at): refused at once, with an error that names it, and left exactly as it is, never claimed nor removed.
notlock="$tmp/notlock/h/o/r/1"
mkdir -p "$notlock/round-1" "$notlock/lock"
echo '{}' >"$notlock/pr.json"
echo notes >"$notlock/round-1/review.md"
echo "$$" >"$notlock/lock/pid"
before=$(cd "$notlock" && find . | LC_ALL=C sort && cat pr.json round-1/review.md lock/pid)
start=$SECONDS
got=$(bash -c 'source "$1/lib/state.sh"; lock_take "$2" "review of this PR" && rc=0 || rc=$?
	lock_release "$2"; exit "$rc"' _ "$root" "$notlock" 2>&1 && echo rc=0 || echo "rc=$?")
eq "lock: a folder without a pid file that holds other files is refused, named" "$got" \
	"Error: not a lock folder (it has no pid file, and holds other files); it was left as it is: $notlock
rc=1"
eq "lock: that folder is refused at once" "$([[ $((SECONDS - start)) -lt 2 ]] && echo fast || echo slow)" fast
eq "lock: that folder is left exactly as it is, even after the run's release" \
	"$(cd "$notlock" && find . | LC_ALL=C sort && cat pr.json round-1/review.md lock/pid)" "$before"
# A lock folder is the tool's only while it holds its pid file alone: removing a lock deletes its pid file, then the
# folder once empty, never anything else. The lock of a run that is gone, in a folder that also holds a PR's rounds
# (GH_PR_REVIEW_STATE pointed a --fresh run there): not taken over; the error names it, the dead run's pid file is
# removed, and every other file is left, readable at its path. The next run is refused as for a folder without a pid
# file that holds other files.
entries() { (cd "$1" && find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort | paste -sd, -); }
dl="$tmp/deadlock"
mkdir -p "$dl/lock/round-1"
echo '{"head_branch":"h"}' >"$dl/lock/pr.json"
echo kept >"$dl/lock/round-1/review.md"
(exit 0) &
gone=$!
wait "$gone" || true
echo "$gone" >"$dl/lock/pid"
got=$(PR_STATE_DIR="$dl" lock_in 'echo ran')
eq "lock: a dead run's lock that holds other files is not taken over, named" "$got" \
	"Note: taking over the lock of a run that is gone (pid $gone): $dl/lock
Error: not a lock folder (it holds other files than the pid file of a run that is gone): that pid file was removed, and the other files were left as they are: $dl/lock
rc=1"
eq "lock: that folder's other files are left, readable at their paths; no takeover lock left" \
	"$(cat "$dl/lock/round-1/review.md" "$dl/lock/pr.json" | paste -sd' ' -) $(entries "$dl/lock") $(entries "$dl")" \
	'kept {"head_branch":"h"} pr.json,round-1 lock'
eq "lock: then that folder is refused as one without a pid file that holds other files" \
	"$(PR_STATE_DIR="$dl" lock_in 'echo ran')" \
	"Error: not a lock folder (it has no pid file, and holds other files); it was left as it is: $dl/lock
rc=1"
eq "lock: and still left, its files readable" "$(cat "$dl/lock/round-1/review.md") $(entries "$dl/lock")" \
	"kept pr.json,round-1"
# A run that releases its lock while something else is in it: its pid file is removed, the other files are left, with
# a warning that names the folder. The release succeeds.
mkdir -p "$tmp/rel"
lock_take "$tmp/rel/lock" "test"
echo data >"$tmp/rel/lock/extra"
lock_release "$tmp/rel/lock" >"$tmp/out" 2>&1 && rc=0 || rc=$?
eq "lock_release: a lock that holds another file: a warning that names it" "rc=$rc $(cat "$tmp/out")" \
	"rc=0 Warning: not a lock folder (it holds other files than this run's pid file): that pid file was removed, and the other files were left as they are: $tmp/rel/lock"
eq "lock_release: its pid file is gone, the other file kept" "$(ls -A "$tmp/rel/lock") $(cat "$tmp/rel/lock/extra")" \
	"extra data"
# Control (passes before and after): a lock that holds its pid file alone is removed, folder and all, by a release and
# by a takeover.
mkdir -p "$tmp/plain"
lock_take "$tmp/plain/own" "test"
lock_release "$tmp/plain/own"
eq "lock_release: control: a lock with its pid file alone is removed" "$(ls -A "$tmp/plain")" ""
mkdir "$tmp/plain/dead"
echo "$gone" >"$tmp/plain/dead/pid"
got=$(bash -c 'source "$1/lib/state.sh"; lock_take "$2" test 2>/dev/null && lock_release "$2" && echo released' \
	_ "$root" "$tmp/plain/dead" 2>&1)
eq "lock: control: a dead run's lock with its pid file alone is taken over, then removed" \
	"$got $(ls -A "$tmp/plain")" "released "
rm -rf "$dl" "$tmp/rel" "$tmp/plain"
# lock_pid on such a folder fails at once, printing nothing, so the run claims it instead of refusing it as one whose
# pid file never came.
mkdir -p "$tmp/nopid"
lock_pid "$tmp/nopid" >"$tmp/out" && rc=0 || rc=$?
eq "lock_pid: a folder without a pid file fails, printing nothing" "rc=$rc out=[$(cat "$tmp/out")]" "rc=1 out=[]"
# A lock whose pid file is made but still empty (its run is writing it): the run waits for it, then is refused.
mkdir -p "$PR_STATE_DIR/lock"
: >"$PR_STATE_DIR/lock/pid"
lock_in 'echo ran' >"$tmp/bg" &
bg=$!
sleep 0.5
echo "$$" >"$PR_STATE_DIR/lock/pid"
wait "$bg"
eq "lock: one whose pid file comes within the wait is not taken over" "$(tail -1 "$tmp/bg") $(cat "$PR_STATE_DIR/lock/pid")" \
	"rc=1 $$"
rm -rf "$PR_STATE_DIR/lock"
# A lock whose pid file stays empty past the wait: its owner can't be checked, so the run is refused, with the command
# that removes it, and the lock is left as it is.
mkdir -p "$PR_STATE_DIR/lock"
: >"$PR_STATE_DIR/lock/pid"
got=$(lock_in 'echo ran')
eq "lock: one that stays without a PID is refused, with how to remove it" "$got" \
	"Error: the lock has no PID, so whether its run is still going can't be checked: $PR_STATE_DIR/lock
A run killed while taking it leaves it so. It is never removed automatically: if no review of this PR is running, remove it, then run again: rm -rf -- $PR_STATE_DIR/lock
rc=1"
eq "lock: one without a PID is left as it is" "$(ls -A "$PR_STATE_DIR/lock") $(find "$PR_STATE_DIR" -maxdepth 1 -name 'lock*' | wc -l | tr -d ' ')" "pid 1"
rm -rf "$PR_STATE_DIR/lock"
# The command to paste names the lock as one operand, whatever the characters in its path: split the way a shell
# would split it (never run), it is exactly rm -rf -- <lock>.
odd="$tmp/Projects Archive/it's \$HOME *"
mkdir -p "$odd/lock"
: >"$odd/lock/pid"
got=$(PR_STATE_DIR="$odd" lock_in 'echo ran')
cmd=$(sed -n 's/.*run again: //p' <<<"$got")
eq "lock: the command to remove it is rm" "${cmd%% *}" rm
got=$( (eval "set -- ${cmd#rm }" && echo "$#" && printf '%s\n' "$@") 2>&1 || echo "eval failed")
eq "lock: the command to remove it, with spaces, ' \$ and * in the path, has exactly its operands" "$got" "3
-rf
--
$odd/lock"
eq "lock: the odd lock is left as it is" "$([[ -d "$odd/lock" ]] && echo there || echo gone)" there
rm -rf "$tmp/Projects Archive"
mkdir -p "$PR_STATE_DIR/lock"
echo "$$" >"$PR_STATE_DIR/lock/pid"
eq "lock: refused while the PID lives (this test's)" "$(lock_in 'echo ran' | tail -1)" "rc=1"
pr_unlock
eq "pr_unlock: releases its own lock" "$([[ -e "$PR_STATE_DIR/lock" ]] && echo there || echo gone)" gone
# Removing a lock: one that is already gone is fine. One that can't be removed (its parent folder is read-only) is
# an error that names it, and the lock stays; a run that held it still ends with its own status, and a takeover that
# can't remove the dead run's lock is refused at once, never retried.
lock_remove "$tmp/never-made" >"$tmp/out" 2>&1 && rc=0 || rc=$?
eq "lock_remove: a lock that is not there is removed" "rc=$rc out=[$(cat "$tmp/out")]" "rc=0 out=[]"
if [[ $(id -u) == 0 ]]; then
	echo "skip lock_remove with a read-only parent: running as root"
else
	mkdir -p "$tmp/ro"
	lock_take "$tmp/ro/lock" "test"
	chmod 500 "$tmp/ro"
	lock_release "$tmp/ro/lock" >"$tmp/out" 2>&1 && rc=0 || rc=$?
	chmod 700 "$tmp/ro"
	eq "lock_release: a lock in a read-only folder is an error that names it" "rc=$rc $(cat "$tmp/out")" \
		"rc=1 Error: could not remove the lock: $tmp/ro/lock"
	eq "lock_release: that lock is still there" "$(cat "$tmp/ro/lock/pid" 2>&1)" "$$"
	rm -rf "$tmp/ro"
	eq "lock: a run whose lock can't be removed on exit says so, and keeps its status" \
		"$(lock_in 'chmod 500 "$PR_STATE_DIR"; echo ran')" "ran
Error: could not remove the lock: $PR_STATE_DIR/lock
rc=0"
	chmod 700 "$PR_STATE_DIR"
	rm -rf "$PR_STATE_DIR/lock"
	# A lock whose pid file can't be read because its parent folder can't be searched: whether it is this run's can't
	# be told, so it is an error that names it, and nothing is deleted; a run still ends with its own status.
	mkdir -p "$tmp/ns"
	lock_take "$tmp/ns/lock" "test"
	chmod 600 "$tmp/ns"
	lock_release "$tmp/ns/lock" >"$tmp/out" 2>&1 && rc=0 || rc=$?
	chmod 700 "$tmp/ns"
	eq "lock_release: a lock in a folder that can't be searched is an error that names it" "rc=$rc $(cat "$tmp/out")" \
		"rc=1 Error: could not read the lock's pid file, so the lock was left as it is: $tmp/ns/lock"
	eq "lock_release: control: that lock is still there" "$(cat "$tmp/ns/lock/pid" 2>&1)" "$$"
	rm -rf "$tmp/ns"
	eq "lock: a run whose lock can't be read on exit says so, and keeps its status" \
		"$(lock_in 'chmod 600 "$PR_STATE_DIR"; exit 3')" "Error: could not read the lock's pid file, so the lock was left as it is: $PR_STATE_DIR/lock
rc=3"
	chmod 700 "$PR_STATE_DIR"
	eq "lock: control: that lock is still there" "$([[ -e "$PR_STATE_DIR/lock/pid" ]] && echo there)" there
	rm -rf "$PR_STATE_DIR/lock"
fi
# Controls (pass before and after): a lock that is not there, or whose folder is not there, is released, silently.
mkdir -p "$tmp/rel0"
lock_release "$tmp/rel0/lock" >"$tmp/out" 2>&1 && rc=0 || rc=$?
eq "lock_release: control: a lock that is not there, silently" "rc=$rc out=[$(cat "$tmp/out")]" "rc=0 out=[]"
lock_release "$tmp/rel0/none/lock" >"$tmp/out" 2>&1 && rc=0 || rc=$?
eq "lock_release: control: a lock whose folder is not there, silently" "rc=$rc out=[$(cat "$tmp/out")]" "rc=0 out=[]"
rm -rf "$tmp/rel0"
mkdir -p "$PR_STATE_DIR/lock"
(exit 0) &
gone=$!
wait "$gone" || true
echo "$gone" >"$PR_STATE_DIR/lock/pid"
got=$(PR_STATE_DIR="$PR_STATE_DIR" bash -c 'source "$1/lib/state.sh"
	rm() { [[ "${!#}" != "$PR_STATE_DIR/lock/pid" ]] || return 1; command rm "$@"; }
	pr_lock && echo entered' _ "$root" 2>&1 && echo rc=0 || echo "rc=$?")
eq "lock: a takeover that can't remove the dead run's lock is refused once" "$got" \
	"Note: taking over the lock of a run that is gone (pid $gone): $PR_STATE_DIR/lock
Error: could not remove the lock: $PR_STATE_DIR/lock
rc=1"
eq "lock: that takeover leaves the dead run's lock, and no takeover lock" \
	"$(cat "$PR_STATE_DIR/lock/pid") $(find "$PR_STATE_DIR" -maxdepth 1 -name 'lock.*')" "$gone "
rm -rf "$PR_STATE_DIR/lock"
# Two runs both see a lock whose PID is gone. The first takes it over; the second must not then remove the first's
# live lock. Their liveness check takes 0.5 s, so the second reads the dead PID before the first replaces the lock,
# and decides after it did.
contend() { # <out-file>: pr_lock in a new process, then holds the lock 1.5 s
	PR_STATE_DIR="$PR_STATE_DIR" bash -c 'set -euo pipefail; LIB_DIR="$1/lib"; source "$1/lib/state.sh"
		kill() { sleep 0.5; command kill "$@"; }
		pr_lock 2>/dev/null; echo entered; sleep 1.5' _ "$root" >"$1" 2>&1 || true
}
(exit 0) &
dead=$!
wait "$dead" || true
mkdir -p "$PR_STATE_DIR/lock"
echo "$dead" >"$PR_STATE_DIR/lock/pid"
contend "$tmp/c1" &
c1=$!
sleep 0.2
contend "$tmp/c2" &
c2=$!
wait "$c1" "$c2"
eq "lock: two runs taking over the same stale lock, exactly one enters" "$(cat "$tmp/c1" "$tmp/c2" | grep -c entered)" 1
eq "lock: two runs taking over, then no lock and no takeover lock left" \
	"$(find "$PR_STATE_DIR" -maxdepth 1 -name 'lock*')" ""
# The same, with three runs started together and no delay.
for trial in 1 2 3; do
	mkdir -p "$PR_STATE_DIR/lock"
	echo "$dead" >"$PR_STATE_DIR/lock/pid"
	for c in 1 2 3; do
		PR_STATE_DIR="$PR_STATE_DIR" bash -c 'set -euo pipefail; source "$1/lib/state.sh"
			pr_lock 2>/dev/null; echo entered; sleep 1' _ "$root" >"$tmp/t$c" 2>&1 &
	done
	wait
	eq "lock: three runs taking over together (trial $trial), exactly one enters" \
		"$(cat "$tmp/t1" "$tmp/t2" "$tmp/t3" | grep -c entered || true)" 1
done
# A takeover lock holds its run's PID too. One whose run is gone (killed while taking over) is never removed: the run
# is refused at once, with the command that removes it, and both locks are left as they are.
mkdir -p "$PR_STATE_DIR/lock" "$PR_STATE_DIR/lock.takeover"
echo "$dead" >"$PR_STATE_DIR/lock/pid"
echo "$dead" >"$PR_STATE_DIR/lock.takeover/pid"
got=$(lock_in 'echo ran')
eq "lock: a takeover lock whose PID is gone is refused, with how to remove it" "$got" \
	"Error: a run (pid $dead) was stopped while taking over the lock, and left its takeover lock: $PR_STATE_DIR/lock.takeover
It is never removed automatically: if no review of this PR is running, remove it, then run again: rm -rf -- $PR_STATE_DIR/lock.takeover
rc=1"
eq "lock: a takeover lock whose PID is gone is left, and the lock too" \
	"$(cat "$PR_STATE_DIR/lock.takeover/pid") $(cat "$PR_STATE_DIR/lock/pid")" "$dead $dead"
# One whose pid file stays empty past the wait: refused the same way.
: >"$PR_STATE_DIR/lock.takeover/pid"
got=$(lock_in 'echo ran')
eq "lock: a takeover lock that stays without a PID is refused, with how to remove it" "$got" \
	"Error: the takeover lock has no PID, so whether its run is still going can't be checked: $PR_STATE_DIR/lock.takeover
A run killed while taking it leaves it so. It is never removed automatically: if no review of this PR is running, remove it, then run again: rm -rf -- $PR_STATE_DIR/lock.takeover
rc=1"
eq "lock: a takeover lock without a PID is left, and the lock too" \
	"$(ls -A "$PR_STATE_DIR/lock.takeover") $(cat "$PR_STATE_DIR/lock/pid")" "pid $dead"
# Once removed as the message says, the next run takes the lock over.
rm -rf "$PR_STATE_DIR/lock.takeover"
eq "lock: after the takeover lock is removed by hand, the lock is taken over" "$(lock_in 'echo ran' | tail -2)" "ran
rc=0"
# A takeover lock whose run lives is waited for, then the lock is taken over.
mkdir -p "$PR_STATE_DIR/lock" "$PR_STATE_DIR/lock.takeover"
echo "$dead" >"$PR_STATE_DIR/lock/pid"
echo "$$" >"$PR_STATE_DIR/lock.takeover/pid"
lock_in 'echo ran' >"$tmp/bg" &
bg=$!
sleep 1
eq "lock: a takeover lock whose run lives is waited for" "$(cat "$PR_STATE_DIR/lock/pid")" "$dead"
rm -rf "$PR_STATE_DIR/lock.takeover"
wait "$bg"
eq "lock: then the lock is taken over" "$(tail -2 "$tmp/bg")" "ran
rc=0"
# For ~10 s at most: then the run is refused, and both locks are left as they are, however long the other run takes.
sleep 30 &
live=$!
mkdir -p "$PR_STATE_DIR/lock" "$PR_STATE_DIR/lock.takeover"
echo "$dead" >"$PR_STATE_DIR/lock/pid"
echo "$live" >"$PR_STATE_DIR/lock.takeover/pid"
eq "lock: a takeover lock whose run lives past the wait, refused" "$(lock_in 'echo ran')" \
	"Error: another run is taking over the lock (pid $live). Lock: $PR_STATE_DIR/lock
rc=1"
eq "lock: a takeover lock whose run lives is left, and the lock too" \
	"$(cat "$PR_STATE_DIR/lock.takeover/pid") $(cat "$PR_STATE_DIR/lock/pid")" "$live $dead"
kill "$live"
wait "$live" 2>/dev/null || true
rm -rf "$PR_STATE_DIR/lock" "$PR_STATE_DIR/lock.takeover"
# A run that has checked the dead PID again under lock.takeover is held there, well past 5 s, before it replaces the
# lock (its removal of the lock, which starts by deleting the dead run's pid file, waits for $tmp/pause to go). A second
# run started meanwhile must not enter; once the first goes on, exactly one of them has entered.
mkdir -p "$PR_STATE_DIR/lock"
echo "$dead" >"$PR_STATE_DIR/lock/pid"
: >"$tmp/pause"
PR_STATE_DIR="$PR_STATE_DIR" bash -c 'set -euo pipefail; source "$1/lib/state.sh"; pause=$2
	rm() {
		if [[ "${!#}" == "$PR_STATE_DIR/lock/pid" && "$(cat "${!#}" 2>/dev/null)" != "$$" ]]; then
			: >"$pause.reached"
			while [[ -e "$pause" ]]; do sleep 0.1; done
		fi
		command rm "$@"
	}
	pr_lock 2>/dev/null; echo entered; sleep 1' _ "$root" "$tmp/pause" >"$tmp/s1" 2>&1 &
s1=$!
n=0
while [[ ! -e "$tmp/pause.reached" && $n -lt 100 ]]; do
	sleep 0.1
	n=$((n + 1))
done
eq "lock: the first run is held after checking the dead PID again" "$([[ -e "$tmp/pause.reached" ]] && echo held)" held
lock_in 'echo entered' >"$tmp/s2" &
s2=$!
sleep 6
eq "lock: while the first run holds the takeover past 5 s, the second does not enter" \
	"$(grep -c entered "$tmp/s2" || true) $(cat "$PR_STATE_DIR/lock/pid" 2>/dev/null)" "0 $dead"
command rm -f "$tmp/pause"
wait "$s1" "$s2" || true
eq "lock: the first run held past 5 s, then released: exactly one enters" \
	"$(cat "$tmp/s1" "$tmp/s2" | grep -c entered || true)" 1
eq "lock: the first run held, then no lock and no takeover lock left" \
	"$(find "$PR_STATE_DIR" -maxdepth 1 -name 'lock*')" ""
# A mkdir that reports success for a folder that is already there, as uutils coreutils 0.10 (the default mkdir on
# Ubuntu 26.04) does when two processes make the same folder at once: the pid file, made with O_EXCL, still lets
# exactly one run in.
mkdir -p "$tmp/uubin"
cat >"$tmp/uubin/mkdir" <<'S'
#!/usr/bin/env bash
command -p mkdir "$@" 2>/dev/null || [[ -d "${!#}" ]]
S
chmod +x "$tmp/uubin/mkdir"
PATH="$tmp/uubin:$PATH" lock_in 'echo entered; sleep 1' >"$tmp/u1" &
u1=$!
PATH="$tmp/uubin:$PATH" lock_in 'echo entered; sleep 1' >"$tmp/u2" &
wait "$u1" "$!" || true
eq "lock: with a mkdir that succeeds on a folder that is there, exactly one of two runs enters" \
	"$(cat "$tmp/u1" "$tmp/u2" | grep -c entered || true) $(find "$PR_STATE_DIR" -maxdepth 1 -name 'lock*')" "1 "

mkdir -p "$PR_STATE_DIR/lock"
echo 999999 >"$PR_STATE_DIR/lock/pid"
pr_unlock
eq "pr_unlock: leaves a lock it does not hold" "$(cat "$PR_STATE_DIR/lock/pid")" 999999
rm -rf "$PR_STATE_DIR/lock"

# ── lock_probe ──
# One read-only check of a lock, the one lock_take decides by: what it finds, then what lock_take would do. Each kind
# of lock is made twice from scratch: lock_probe on one (and lock_check, the preview gc --dry-run prints), lock_take
# on the other. lock_probe changes nothing; lock_check fails, with lock_take's first error, exactly when lock_take
# does. Read-only folders: not as root.
probe_fixture() { # <dir> <kind>: <dir>/lock as <kind>
	rm -rf "$1"
	mkdir -p "$1"
	case "$2" in
	free) ;;
	parent-ro) chmod 500 "$1" ;;
	file) echo mine >"$1/lock" ;;
	empty) mkdir "$1/lock" ;;
	empty-ro) mkdir -m 500 "$1/lock" ;;
	notlock) mkdir "$1/lock" && echo mine >"$1/lock/notes" ;;
	nopid) mkdir "$1/lock" && : >"$1/lock/pid" ;;
	live) mkdir "$1/lock" && echo "$$" >"$1/lock/pid" ;;
	pid-dangling) mkdir "$1/lock" && ln -s "$1/nowhere" "$1/lock/pid" ;;
	*)
		mkdir "$1/lock"
		echo "$dead" >"$1/lock/pid"
		case "$2" in
		dead-empty-takeover) mkdir "$1/lock.takeover" ;;
		taking) mkdir "$1/lock.takeover" && echo "$$" >"$1/lock.takeover/pid" ;;
		takeover-dead) mkdir "$1/lock.takeover" && echo "$dead" >"$1/lock.takeover/pid" ;;
		takeover-nopid) mkdir "$1/lock.takeover" && : >"$1/lock.takeover/pid" ;;
		takeover-notlock) mkdir "$1/lock.takeover" && echo mine >"$1/lock.takeover/notes" ;;
		takeover-file) echo mine >"$1/lock.takeover" ;;
		dead-notlock) echo mine >"$1/lock/notes" ;;
		cannot-remove) mkdir "$1/lock.takeover" && chmod 500 "$1" ;;
		esac
		;;
	esac
}
probe_cases="free:free parent-ro:cannot file:cannot empty:empty empty-ro:cannot notlock:notlock nopid:nopid pid-dangling:cannot
	live:live_$$ dead:takeover_$dead dead-empty-takeover:takeover_$dead taking:taking_$$ takeover-dead:takeover-dead_$dead
	takeover-nopid:takeover-nopid takeover-notlock:takeover-notlock takeover-file:cannot dead-notlock:dead-notlock_$dead
	cannot-remove:cannot-remove"
for c in $probe_cases; do
	kind=${c%%:*}
	if [[ $(id -u) == 0 && ($kind == *-ro || $kind == cannot-remove) ]]; then
		echo "skip lock_probe $kind: running as root"
		continue
	fi
	probe_fixture "$tmp/probe" "$kind"
	before=$(cd "$tmp/probe" && find . -exec ls -ld {} + | sed 's/  */ /g' | cut -d' ' -f1,5,9- | LC_ALL=C sort)
	got=$(lock_probe "$tmp/probe/lock")
	check_err=$(lock_check "$tmp/probe/lock" "review of this PR" 2>&1) && check_rc=0 || check_rc=$?
	eq "lock_probe: $kind" "${got// /_}" "${c#*:}"
	eq "lock_probe: $kind, nothing changed" \
		"$(cd "$tmp/probe" && find . -exec ls -ld {} + | sed 's/  */ /g' | cut -d' ' -f1,5,9- | LC_ALL=C sort)" "$before"
	chmod 700 "$tmp/probe"
	probe_fixture "$tmp/probe" "$kind"
	take_err=$(bash -c 'source "$1/lib/state.sh"; lock_take "$2" "review of this PR"' _ "$root" "$tmp/probe/lock" 2>&1) &&
		take_rc=0 || take_rc=$?
	eq "lock_check: $kind, as lock_take: its exit code and first error" \
		"$check_rc $(grep -m1 '^Error' <<<"$check_err" || true)" "$take_rc $(grep -m1 '^Error' <<<"$take_err" || true)"
	chmod -R u+rwx "$tmp/probe"
done
rm -rf "$tmp/probe"

# ── pr.json ──
eq "pr_json_get: no file, nothing" "$(pr_json_get clone)" ""
pr_json_set clone "/repos/r"
pr_json_set worktree "/repos/r.reviews/h/42"
pr_json_set clone "/repos/r2"
eq "pr_json_get: a value" "$(pr_json_get clone)" "/repos/r2"
eq "pr_json_get: another value" "$(pr_json_get worktree)" "/repos/r.reviews/h/42"
eq "pr_json_get: a missing key, nothing" "$(pr_json_get head_branch)" ""
eq "pr_json_set: one object" "$(jq -c 'keys' "$PR_STATE_DIR/pr.json")" '["clone","worktree"]'
jq '.loop = {"rounds": [1, 2]} | .draft = false' "$PR_STATE_DIR/pr.json" >"$tmp/pr.json"
mv "$tmp/pr.json" "$PR_STATE_DIR/pr.json"
eq "pr_json_get: an object, compact" "$(pr_json_get loop)" '{"rounds":[1,2]}'
eq "pr_json_get: false is a value" "$(pr_json_get draft)" "false"
echo 'not json' >"$PR_STATE_DIR/pr.json"
got=$(pr_json_get clone 2>&1) && rc=0 || rc=$?
eq "pr_json_get: an invalid file is an error" "$rc $got" "1 Error: invalid PR state file: $PR_STATE_DIR/pr.json"
pr_json_set clone x 2>/dev/null && rc=0 || rc=$?
eq "pr_json_set: an invalid file is an error, left as it is" "$rc $(cat "$PR_STATE_DIR/pr.json")" "1 not json"
for bad in '{"clone":"a"} {"clone":"b"}' '' '["a"]'; do
	printf '%s' "$bad" >"$PR_STATE_DIR/pr.json"
	got=$(pr_json_get clone 2>&1) && rc=0 || rc=$?
	eq "pr_json_get: '$bad' is not one JSON object, an error that names the file" "$rc $got" \
		"1 Error: invalid PR state file: $PR_STATE_DIR/pr.json"
	got=$(pr_json_set clone x 2>&1) && rc=0 || rc=$?
	eq "pr_json_set: '$bad' is not one JSON object, an error, left as it is" "$rc $got $(cat "$PR_STATE_DIR/pr.json")" \
		"1 Error: invalid PR state file: $PR_STATE_DIR/pr.json $bad"
done

# ── run folders ──
run=$(run_dir_new)
[[ "$run" =~ ^$PR_STATE_DIR/run-[0-9]{8}T[0-9]{6}$ && -d "$run" ]] && ok=yes || ok=no
eq "run_dir_new: run-<UTC time>" "$ok" yes
# The same second for the next ones: a fixed clock.
date() { echo 20261126T091200; }
run=$(run_dir_new)
run2=$(run_dir_new)
eq "run_dir_new: a second one in the same second gets a suffix" "${run2#"$run"}" "-2"
eq "run_dir_finish: a post makes round-<K>" "$(run_dir_finish "$run2" 1)" "$PR_STATE_DIR/round-1"
got=$(run_dir_finish "$run" 1 2>&1)
eq "run_dir_finish: round-<K> taken, the run keeps its name" "$got" \
	"Warning: $PR_STATE_DIR/round-1 already exists; the run folder keeps its name.
$run"
eq "run_dir_finish: preview-<time>" "$(run_dir_finish "$run" preview 2>/dev/null)" "$PR_STATE_DIR/preview-${run##*/run-}"
run3=$(run_dir_new)
[[ "${run3##*/run-}" != "${run##*/run-}" ]] && ok=yes || ok=no
eq "run_dir_new: a time a preview has is not reused" "$ok" yes
unset -f date

# ── permissions ──
# The PR's folder and its run folders are this user's only, whatever the umask, whichever call makes them first.
# shellcheck disable=SC2012 # the mode column only
mode() { ls -ld "$1" | cut -c1-10; }
old_umask=$(umask)
umask 022
for maker in lock json run check; do
	PR_STATE_DIR="$tmp/perm-$maker/h/o/r/1"
	case $maker in
	lock) lock_in 'true' >/dev/null ;;
	json) pr_json_set clone x ;;
	run) run=$(run_dir_new) ;;
	check) loop_check_save "$(loop_decide_json '[]' '{}' new false)" ;;
	esac
	eq "permissions: umask 022, the PR folder made by $maker is 0700" "$(mode "$PR_STATE_DIR")" drwx------
	eq "permissions: umask 022, the folders above it made by $maker are 0700" "$(mode "$tmp/perm-$maker/h")" drwx------
done
eq "permissions: umask 022, a run folder is 0700" "$(mode "$run")" drwx------
PR_STATE_DIR="$tmp/perm-old/h/o/r/1"
mkdir -p "$PR_STATE_DIR"
chmod 755 "$PR_STATE_DIR"
run=$(run_dir_new)
eq "permissions: a PR folder made before is made 0700" "$(mode "$PR_STATE_DIR") $(mode "$run")" "drwx------ drwx------"
umask "$old_umask"

# ── the state folder's marker ──
# A run marks its state folder (gc knows it by that, whoever's it is): one made before the marker gets it from the next
# run, which goes on as before; a marker that is there is left as it is; a PR folder outside the state folder marks
# nothing; a state folder where it can't be written is no error.
there() { if [[ -e "$1" || -L "$1" ]]; then echo there; else echo gone; fi; }
GH_PR_REVIEW_STATE="$tmp/marked"
PR_STATE_DIR=$(pr_state_dir h o r 1)
mkdir -p "$PR_STATE_DIR/round-1"
echo '{"clone":"c"}' >"$PR_STATE_DIR/pr.json"
run=$(run_dir_new)
eq "marker: a state folder made before it gets it at its top" "$(cat "$tmp/marked/.gh-pr-review-state")" \
	"gh-pr-review state folder"
eq "marker: this user's only" "$(mode "$tmp/marked/.gh-pr-review-state")" -rw-------
eq "marker: the run goes on, with what was there" "$(pr_json_get clone) $(cd "$PR_STATE_DIR" && echo *)" \
	"c pr.json round-1 ${run##*/}"
echo mine >"$tmp/marked/.gh-pr-review-state"
pr_json_set clone d
eq "marker: one that is there is left as it is" "$(cat "$tmp/marked/.gh-pr-review-state")" mine
PR_STATE_DIR="$tmp/elsewhere/h/o/r/1"
pr_state_mkdir
eq "marker: none for a PR folder outside the state folder" "$(there "$tmp/elsewhere/.gh-pr-review-state")" gone
GH_PR_REVIEW_STATE="$tmp/ro-root"
PR_STATE_DIR=$(pr_state_dir h o r 1)
mkdir -p "$PR_STATE_DIR"
chmod 500 "$tmp/ro-root"
pr_state_mkdir && rc=0 || rc=$?
chmod 700 "$tmp/ro-root"
eq "marker: a state folder where it can't be written, no error" "$rc $(there "$tmp/ro-root/.gh-pr-review-state")" \
	"0 gone"
# The PR's folder is marked too, .gh-pr-review-pr with the PR's <host>/<owner>/<repo>/<N>: gc --purge takes a PR folder
# as the tool's only by what is in it. One made before the marker gets it from the next run, which goes on as before;
# one that is there is left as it is; one that can't be written is no error; none outside the state folder.
GH_PR_REVIEW_STATE="$tmp/marked"
PR_STATE_DIR=$(pr_state_dir GHE.local:8443 O R 2)
mkdir -p "$PR_STATE_DIR/round-1"
echo '{"clone":"c"}' >"$PR_STATE_DIR/pr.json"
pr_json_set worktree w
eq "PR marker: a PR folder made before it gets it, with its key" "$(cat "$PR_STATE_DIR/.gh-pr-review-pr")" \
	"ghe.local:8443/o/r/2"
eq "PR marker: this user's only" "$(mode "$PR_STATE_DIR/.gh-pr-review-pr")" -rw-------
eq "PR marker: the run goes on, with what was there" "$(pr_json_get clone) $(pr_json_get worktree)" "c w"
echo mine >"$PR_STATE_DIR/.gh-pr-review-pr"
run=$(run_dir_new)
eq "PR marker: one that is there is left as it is" "$(cat "$PR_STATE_DIR/.gh-pr-review-pr")" mine
PR_STATE_DIR=$(pr_state_dir h o r 3)
mkdir -p "$PR_STATE_DIR/.gh-pr-review-pr"
pr_state_mkdir && rc=0 || rc=$?
eq "PR marker: one that can't be written, no error" "$rc $(ls -A "$PR_STATE_DIR/.gh-pr-review-pr")" "0 "
PR_STATE_DIR="$tmp/elsewhere/h/o/r/1"
pr_state_mkdir
eq "PR marker: none for a PR folder outside the state folder" "$(there "$PR_STATE_DIR/.gh-pr-review-pr")" gone
unset GH_PR_REVIEW_STATE
PR_STATE_DIR=$(pr_state_dir github.com o r 42)

# ── loop-check.md ──
loop_check_save "$(loop_decide_json '[]' '{}' new false)"
eq "loop_check_save: loop_text in loop-check.md" "$(sed -n 1p "$PR_STATE_DIR/loop-check.md")" "Loop check for round 1: run"
# A loop-check.md that is a folder is not written into: a warning, and no temporary file left, in it or next to it.
mv "$PR_STATE_DIR/loop-check.md" "$tmp/loop-check.md"
mkdir "$PR_STATE_DIR/loop-check.md"
got=$(loop_check_save "$(loop_decide_json '[]' '{}' new false)" 2>&1)
eq "loop_check_save: loop-check.md a folder, a warning" "$got" "Warning: could not write $PR_STATE_DIR/loop-check.md"
eq "loop_check_save: loop-check.md a folder, nothing written in it or next to it" \
	"$(ls -A "$PR_STATE_DIR/loop-check.md") $(cd "$PR_STATE_DIR" && echo loop-check*)" " loop-check.md"
rmdir "$PR_STATE_DIR/loop-check.md"
mv "$tmp/loop-check.md" "$PR_STATE_DIR/loop-check.md"
# A diagnosis that fails half-way keeps the last complete one, and leaves no temporary file.
loop_text() {
	echo "Loop check for round 2: half"
	return 1
}
got=$(loop_check_save '{}' 2>&1)
eq "loop_check_save: a failed diagnosis is a warning" "$got" "Warning: could not write $PR_STATE_DIR/loop-check.md"
eq "loop_check_save: a failed diagnosis keeps the last one" "$(sed -n 1p "$PR_STATE_DIR/loop-check.md")" \
	"Loop check for round 1: run"
eq "loop_check_save: no temporary file left" "$(cd "$PR_STATE_DIR" && echo loop-check*)" loop-check.md

# The temporary files are the tool's by their names, which no file of yours has: .pr.json.tmp.<pid> and
# .loop-check.md.tmp.XXXXXX, next to the file they replace, so the move is one rename. Seen while they are written.
PR_STATE_DIR=$(pr_state_dir github.com o r 43)
tmps() { # the temporary files in the PR's folder, one per line
	local f
	for f in "$PR_STATE_DIR"/.*tmp* "$PR_STATE_DIR"/*tmp*; do
		[[ ! -e "$f" ]] || echo "${f##*/}"
	done
}
loop_text() { tmps; }
loop_check_save '{}'
eq "loop_check_save: its temporary file is .loop-check.md.tmp.XXXXXX" \
	"$(grep -cE '^\.loop-check\.md\.tmp\.[A-Za-z0-9]{6}$' "$PR_STATE_DIR/loop-check.md") [$(tmps)]" "1 []"
seen="$tmp/seen"
: >"$seen"
jq() {
	tmps >>"$seen"
	command jq "$@"
}
pr_json_set clone y
unset -f jq
eq "pr_json_set: its temporary file is .pr.json.tmp.<pid>" "$(cat "$seen") $(pr_json_get clone)" ".pr.json.tmp.$$ y"
eq "pr_json_set: no temporary file left" "[$(tmps)]" "[]"

rm -rf "$tmp"
finished=true
exit "$fail"
