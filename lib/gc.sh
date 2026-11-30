#!/usr/bin/env bash
# gh pr-review gc: removes the review worktrees and private refs of merged and closed PRs. Functions only.
# Uses state_root, lock_pid, lock_take, lock_release, path_absent and pr_json_get (lib/state.sh), rgit and clone_root
# (lib/clones.sh), pr_key, pr_refs, owned_worktree, reviews_check, clone_lock, missing_path, path_within and
# paths_overlap (lib/worktree.sh), and use_gh_user (lib/common.sh).
#
# The run's settings and results are globals: GC_DRY, GC_PURGE, GC_USER and GC_ROOT; the locks held (GC_PR_LOCK,
# GC_CLONE_LOCK), released on exit; its temporary file (GC_ERR); and, for the PR at hand, GC_DONE (what was
# removed), GC_LEFT (why something was left: a failure), GC_SKIP (why the PR was skipped, not an error) and GC_KEEP
# (what --purge keeps in its state folder).

gc_usage() {
	echo "Usage: gh pr-review gc [--dry-run] [--purge] [-u <login>]"
	echo "Removes the review worktree and the private refs of each merged or closed PR in the state folder."
	echo "  --dry-run   print what it would do, and change nothing"
	echo "  --purge     also remove the PR's state folder: its runs, pr.json and the last loop check"
	echo "  -u <login>  the gh account that reads the PRs' states (default: the one in the PR's pr.json, else"
	echo "              GH_PR_REVIEW_USER, else the active one)"
}

# The first error line of a message (else its first line), without its "Error: ": a lock taken over prints a note
# first.
gc_why() { # <text>
	local line
	line=$(grep -m1 '^Error: ' <<<"$1") || line=${1%%$'\n'*}
	printf '%s\n' "${line#Error: }"
}

# Prints the PID of the live process that holds the lock folder <lock>; fails when none does (no lock, no PID, or a
# PID that is gone).
gc_holder() { # <lock>
	local pid
	[[ -e "$1/pid" ]] && pid=$(lock_pid "$1") && [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null &&
		printf '%s\n' "$pid"
}

# For --dry-run: fails, printing the error lock_take would print, when the lock folder <lock>, which no live process
# holds (gc_holder), could not be taken as things are. Changes nothing. A lock that is not there is made, unless the
# folder it goes in can't be changed; an empty lock folder is claimed; a lock whose run is gone is taken over, under
# <lock>.takeover. Refused: a lock that is not a folder; one without a pid file that holds other files; one whose pid
# file holds no PID; a takeover lock that is not an empty folder; the lock of a run that is gone when it holds other
# files, or its folder can't be changed (lock_remove).
gc_lock_check() { # <lock>
	local take="$1.takeover" pid
	if [[ ! -e "$1" && ! -L "$1" ]]; then
		[[ ! -w "${1%/*}" || ! -x "${1%/*}" ]] || return 0
		echo "Error: could not take the lock: $1" >&2
		return 1
	fi
	if [[ ! -d "$1" ]]; then
		echo "Error: could not take the lock: $1" >&2
		return 1
	fi
	if [[ ! -e "$1/pid" ]]; then
		[[ -n "$(ls -A "$1" 2>/dev/null)" ]] || return 0
		echo "Error: not a lock folder (it has no pid file, and holds other files); it was left as it is: $1" >&2
		return 1
	fi
	pid=$(cat "$1/pid" 2>/dev/null || true)
	if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
		echo "Error: the lock has no PID, so whether its run is still going can't be checked: $1" >&2
		return 1
	fi
	if [[ -e "$take" || -L "$take" ]]; then
		if [[ ! -d "$take" ]]; then
			echo "Error: could not take the lock: $1" >&2
			return 1
		elif [[ -e "$take/pid" ]]; then
			pid=$(cat "$take/pid" 2>/dev/null || true)
			if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
				echo "Error: the takeover lock has no PID, so whether its run is still going can't be checked: $take" >&2
			elif kill -0 "$pid" 2>/dev/null; then
				echo "Error: another run is taking over the lock (pid $pid). Lock: $1" >&2
			else
				echo "Error: a run (pid $pid) was stopped while taking over the lock, and left its takeover lock: $take" >&2
			fi
			return 1
		elif [[ -n "$(ls -A "$take" 2>/dev/null)" ]]; then
			echo "Error: not a lock folder (it has no pid file, and holds other files); it was left as it is: $take" >&2
			return 1
		fi
	fi
	if [[ ! -w "${1%/*}" ]]; then
		echo "Error: could not remove the lock: $1" >&2
		return 1
	fi
	if [[ "$(ls -A "$1" 2>/dev/null)" != pid ]]; then
		echo "Error: not a lock folder (it holds other files than the pid file of a run that is gone): that pid file was" \
			"removed, and the other files were left as they are: $1" >&2
		return 1
	fi
}

# Takes the lock folder <lock> for gc (lock_take), or, with --dry-run, checks that it could (gc_lock_check). Fails,
# printing why, as they do.
gc_lock() { # <lock>
	if [[ $GC_DRY == true ]]; then
		gc_lock_check "$1"
	else
		lock_take "$1" "review of this PR"
	fi
}

# Adds <item> to GC_DONE, the list of what was removed (or would be, with --dry-run).
gc_done() { # <item>
	GC_DONE="${GC_DONE:+$GC_DONE, }$1"
}

# True when the physical path <path> is where the run puts the PR's review worktree: <reviews>/<host>/<owner>/<repo>/
# <branch>/<N>, with <branch> one folder.
gc_shape() { # <path> <reviews> <pr-key>
	local rest=${1#"$2/${3%/*}/"}
	[[ "$1" == "$2/${3%/*}/"* && "$rest" == */"${3##*/}" ]] || return 1
	rest=${rest%/*}
	[[ -n "$rest" && "$rest" != */* && "$rest" != . && "$rest" != .. ]]
}

# Prints the first entries of git's status <status> (three, then how many more), on one line.
gc_entries() { # <status>
	local line list="" n=0
	while IFS= read -r line; do
		n=$((n + 1))
		[[ $n -gt 3 ]] || list="${list:+$list, }$line"
	done <<<"$1"
	[[ $n -le 3 ]] || list="$list and $((n - 3)) more"
	printf '%s\n' "$list"
}

# Prints the status of the checkout <dir> as gc needs it to be empty: every change, every untracked and every ignored
# file, every submodule change, whatever the config says; the index is never written (--no-optional-locks), hooks and
# fsmonitor are off (rgit). <git> is the options that place the repository, if any. Fails when git can't tell.
gc_status() { # <dir> [<git>...]
	local dir=$1
	shift
	rgit --no-optional-locks -C "$dir" "$@" status --porcelain --untracked-files=all --ignored --ignore-submodules=none
}

# Removes the PR's review worktree, <saved> in pr.json, from <clone> (a physical path) with `git worktree remove`,
# without --force. Only when every check passes: it is a worktree of the clone and git, run in it, agrees
# (owned_worktree); its physical path is where the run puts it, in the checked <reviews> (gc_shape), with no .git and no
# working tree on the way (reviews_check); it holds neither the state folder nor the PR's folder, nor is in the PR's
# folder; and it is clean: `git status`, with untracked and ignored files and submodule changes, prints nothing. So
# nothing that is not the tool's goes with it: another run's state folder, a checkout or a file of yours in it is
# untracked or ignored, a change to the PR's files is a change. git's own check without --force is a second net (it does
# not look at ignored files, and refuses a worktree that holds submodules). Otherwise it is left as it is, and GC_LEFT
# says why: for one that is not clean, its first entries and the command that removes it anyway. A worktree whose folder
# is confirmed gone (path_absent) and that the clone does not list is done: nothing to remove. One that the clone still
# lists (deleted outside git) has that one registration removed, only when its path, symlinks resolved, is the one
# recorded, where the run puts it, with no .git and no working tree on the way (the same checks); else it is left. Never
# `git worktree prune`: it would drop the registrations of the clone's other worktrees whose folders are missing (on a
# volume that is not mounted). Sets GC_WT to the worktree's physical path when it is the tool's, for gc_tidy.
gc_worktree() { # <clone> <reviews> <pr-key> <saved>
	local saved=$4 real list err why="" gone=false root status
	GC_WT=""
	[[ -n "$saved" ]] || return 0
	if [[ "$saved" != /* ]]; then
		why="it is not an absolute path"
	elif path_absent "$saved"; then
		if ! real=$(missing_path "$saved"); then
			why="where it leads can't be told"
		elif ! list=$(rgit -C "$1" worktree list --porcelain); then
			why="could not list the worktrees of $1"
		elif grep -qxF -e "worktree $real" -e "worktree $saved" <<<"$list"; then
			gone=true
		fi
		if [[ -n "$why" ]]; then
			:
		elif [[ "$real" != "$saved" ]]; then
			# Its folder gone, and not registered: nothing to remove. Else not the folder git knows.
			[[ $gone == true ]] || return 0
			why="it leads to $real now (a symlink on the way), and $1 still lists it"
		elif ! gc_shape "$real" "$2" "$3"; then
			[[ $gone == true ]] || return 0
			why="it is not where the run puts it ($2/${3%/*}/<branch>/${3##*/})"
		elif ! err=$(reviews_check "$2" "$real" 2>&1); then
			[[ $gone == true ]] || return 0
			why=$(gc_why "$err")
		else
			GC_WT=$real
			[[ $gone == true ]] || return 0
		fi
	elif ! owned_worktree "$1" "$saved"; then
		why="it is not a worktree of $1"
	else
		real=$(cd -P "$saved" && pwd -P)
		root=$(missing_path "$(state_root)") || root=""
		if ! gc_shape "$real" "$2" "$3"; then
			why="it is not where the run puts it ($2/${3%/*}/<branch>/${3##*/})"
		elif ! err=$(reviews_check "$2" "${real%/*}" 2>&1); then
			why=$(gc_why "$err")
		elif [[ -z "$root" ]] || path_within "$root" "$real"; then
			why="it holds the state folder $(state_root)"
		elif paths_overlap "$real" "${PR_STATE_DIR:?}"; then
			why="it and the PR's state folder, $PR_STATE_DIR, overlap"
		elif ! status=$(gc_status "$real" 2>&1); then
			why="git could not read its status: $(gc_why "$status")"
		elif [[ -n "$status" ]]; then
			printf -v why 'it is not clean (%s); to remove it with them: git -C %q worktree remove --force %q' \
				"$(gc_entries "$status")" "$1" "$real"
		else
			GC_WT=$real
		fi
	fi
	if [[ -n "$why" ]]; then
		GC_LEFT="the worktree $saved was left as it is: $why"
		return 0
	fi
	if [[ $GC_DRY == false ]] &&
		! err=$(rgit -C "$1" worktree remove --end-of-options "$real" 2>&1); then
		GC_LEFT="git could not remove the worktree $saved: $(gc_why "$err")"
		return 0
	fi
	if [[ $gone == true ]]; then
		gc_done "the worktree $saved (its folder was already gone)"
	else
		gc_done "the worktree $saved"
	fi
}

# Deletes the PR's private refs in <clone>, every ref under refs/pr-review/<pr-key>/ (pr_refs): its head, base and
# round pins. One `update-ref --stdin` transaction, each delete with the value just read, so all go or none. With
# --no-deref: a symbolic ref there is deleted itself, never the ref it points at (a branch of yours); its value check
# is then against that ref's object, as for-each-ref read it.
gc_refs() { # <clone> <pr-key>
	local refs list n err
	refs=$(pr_refs "$2") || return 1
	if ! list=$(rgit -C "$1" for-each-ref --format='delete %(refname) %(objectname)' "$refs"); then
		GC_LEFT="${GC_LEFT:+$GC_LEFT; }could not list the PR's refs in $1"
		return 0
	fi
	[[ -n "$list" ]] || return 0
	n=$(grep -c . <<<"$list")
	if [[ $GC_DRY == false ]] && ! err=$(printf '%s\n' "$list" | rgit -C "$1" update-ref --no-deref --stdin 2>&1); then
		GC_LEFT="${GC_LEFT:+$GC_LEFT; }git could not delete the PR's refs in $1: $(gc_why "$err")"
		return 0
	fi
	if [[ $n == 1 ]]; then gc_done "1 ref"; else gc_done "$n refs"; fi
}

# Removes the folder <dir> when it is empty (rmdir), and succeeds; also when it is not there, or not a folder. Fails
# (1) when it holds anything: it stays, as expected. Fails (2) when rmdir could not remove it otherwise (its parent is
# read-only…), adding why to GC_LEFT: a failure.
gc_rmdir() { # <dir>
	local err
	[[ -d "$1" ]] || return 0
	err=$(rmdir "$1" 2>&1) && return 0
	[[ -e "$1" ]] || return 0
	[[ -z "$(ls -A "$1" 2>/dev/null)" ]] || return 1
	GC_LEFT="${GC_LEFT:+$GC_LEFT; }could not remove the folder $1: ${err##*: }"
	return 2
}

# Removes the folders that are left empty in <reviews>: the ones above the worktree <path> (when given) up to
# <reviews>, the folders above the PR's clone lock in .locks, .locks, and <reviews> itself, each only when it is empty
# (gc_rmdir: one that rmdir can't remove otherwise is a failure). Nothing in them is ever deleted.
gc_tidy() { # <reviews> <pr-key> [<path>]
	local d
	if [[ -n "${3:-}" ]]; then
		d=${3%/*}
		while [[ "$d" == "$1/"* ]]; do
			gc_rmdir "$d" || return 0
			d=${d%/*}
		done
	fi
	d="$1/.locks/${2%/*}"
	while [[ "$d" == "$1/.locks"* ]]; do
		gc_rmdir "$d" || return 0
		d=${d%/*}
	done
	gc_rmdir "$1" || true
}

# Takes the clone's lock for the PR (clone_lock), or, with --dry-run, checks what it checks, and that the lock could be
# taken (gc_lock_check). Fails, printing why, as it does.
gc_clone_lock() { # <clone> <pr-key>
	local reviews
	[[ $GC_DRY == true ]] || {
		clone_lock "$1" "$2"
		return
	}
	reviews="$1.reviews"
	reviews_check "$reviews" "$reviews/.locks/$2" || return 1
	if [[ -n "${PR_STATE_DIR:-}" ]] && paths_overlap "$reviews/.locks/$2" "$PR_STATE_DIR"; then
		echo "Error: the clone's lock for the PR, $reviews/.locks/$2, and the PR's state folder, $PR_STATE_DIR," \
			"overlap; nothing was made." >&2
		return 1
	fi
	[[ ! -e "$reviews/.locks/$2" && ! -L "$reviews/.locks/$2" ]] || gc_lock_check "$reviews/.locks/$2"
}

# Cleans up the PR in the clone that pr.json names, <clone>: under the clone's lock for the PR (gc_clone_lock, which
# checks <clone>.reviews first; with --dry-run, that it could be taken), removes its review worktree <saved>
# (gc_worktree) and then, unless the worktree was left, its refs (gc_refs), releases the lock, then removes the folders
# left empty (gc_tidy). A clone that is not there (deleted, or on a volume that is not mounted) is a skip; a path that
# is not a clone's top folder, or a .reviews that is not the tool's, leaves all.
gc_clone() { # <clone> <pr-key> <saved>
	local clone reviews lock pid err
	if [[ "$1" != /* ]]; then
		GC_LEFT="pr.json's clone is not an absolute path, so nothing was removed: $1"
		return 0
	fi
	if path_absent "$1"; then
		GC_SKIP="its clone is not there (deleted, or on a volume that is not mounted), so nothing was removed: $1"
		return 0
	fi
	if ! clone=$(cd -P "$1" 2>/dev/null && pwd -P) || [[ "$(clone_root "$clone" || true)" != "$clone" ]]; then
		GC_LEFT="$1 is not the top folder of a clone, so nothing was removed"
		return 0
	fi
	reviews="$(dirname "$clone")/$(basename "$clone").reviews"
	lock="$reviews/.locks/$2"
	if pid=$(gc_holder "$lock"); then
		GC_SKIP="a review of it is running (pid $pid)"
		return 0
	fi
	# In a subshell, so its messages can be read: the lock's pid file still holds this process's PID ($$).
	if ! err=$(gc_clone_lock "$clone" "$2" 2>&1); then
		[[ $GC_DRY == true || -z "$err" ]] || printf '%s\n' "$err" >&2
		if pid=$(gc_holder "$lock"); then
			GC_SKIP="a review of it is running (pid $pid)"
		else
			GC_LEFT="nothing was removed: $(gc_why "$err")"
		fi
		return 0
	fi
	[[ $GC_DRY == true || -z "$err" ]] || printf '%s\n' "$err" >&2
	[[ $GC_DRY == true ]] || GC_CLONE_LOCK=$lock
	gc_worktree "$clone" "$reviews" "$2" "$3"
	# A worktree left leaves the PR as it is: its refs stay with it, so a later gc can finish both.
	[[ -n "$GC_LEFT" ]] || gc_refs "$clone" "$2"
	[[ $GC_DRY == false ]] || return 0
	GC_CLONE_LOCK=""
	lock_release "$lock" || GC_LEFT="${GC_LEFT:+$GC_LEFT; }could not release the clone's lock $lock"
	gc_tidy "$reviews" "$2" "$GC_WT"
}

# True when <path>, in a PR's state folder, is what a run makes there, by its exact name and its type: the files
# pr.json, loop-check.md and the PR's marker .gh-pr-review-pr (pr_state_mkdir), and the temporary files
# .pr.json.tmp.<pid> (pr_json_set) and .loop-check.md.tmp.XXXXXX (loop_check_save); the folders run-<time> and
# preview-<time>, <time> as run_dir_new writes it (20260131T235959, then -2, -3… when taken), and round-<K>, K a round.
# Never a symlink, nor anything else: a look-alike is not deleted, nor are the temporary files of earlier versions,
# pr.json.<pid> and loop-check.md.XXXXXX, which a file of yours may look like (loop-check.md.backup).
gc_artifact() { # <path>
	local name=${1##*/} re
	[[ ! -L "$1" ]] || return 1
	if [[ -f "$1" ]]; then
		re='^(pr\.json|loop-check\.md|\.gh-pr-review-pr|\.pr\.json\.tmp\.[0-9]+|'
		re+='\.loop-check\.md\.tmp\.[A-Za-z0-9]{6})$'
	elif [[ -d "$1" ]]; then
		re='^((run|preview)-[0-9]{8}T[0-9]{6}(-([2-9]|[1-9][0-9]+))?|round-[1-9][0-9]*)$'
	else
		return 1
	fi
	[[ "$name" =~ $re ]]
}

# Prints why the run folder <run> (run-, preview- or round-, which --purge deletes with all it holds) may hold what is
# not the run's, and succeeds; fails when it holds only what a run writes there. A run writes no .git, no marker
# (.gh-pr-review-state, .gh-pr-review-pr), no pr.json, no loop-check.md and no lock there: one of them, found without
# following symlinks, is another checkout or another state folder, whoever made it. The one exception is a --fresh
# run's checkout, <run>/repo with its .git folder: it must be clean (gc_status: then all it holds is the PR's files, and
# names in it are the repo's), hold no other .git (a submodule, a checkout of yours), and have no linked worktree
# elsewhere. A folder that can't be searched, or a status git can't give, is a refusal too.
gc_run_foreign() { # <run>
	local repo="$1/repo" status hit=""
	if [[ -d "$repo" && ! -L "$repo" && -d "$repo/.git" && ! -L "$repo/.git" ]]; then
		if ! status=$(gc_status "$repo" --git-dir=.git --work-tree=. 2>&1); then
			printf 'git could not read the status of its --fresh checkout %s: %s\n' "$repo" "$(gc_why "$status")"
			return 0
		elif [[ -n "$status" ]]; then
			printf 'its --fresh checkout %s is not clean (%s)\n' "$repo" "$(gc_entries "$status")"
			return 0
		elif [[ -e "$repo/.git/worktrees" && -n "$(ls -A "$repo/.git/worktrees" 2>&1)" ]]; then
			printf 'its --fresh checkout %s has worktrees elsewhere (%s)\n' "$repo" "$repo/.git/worktrees"
			return 0
		fi
		hit=$(cd "$1" && find . -path ./repo/.git -prune -o -path './repo/*' -name .git -print -o ! -path './repo/*' \
			\( -name .git -o -name .gh-pr-review-state -o -name .gh-pr-review-pr -o -name pr.json -o -name loop-check.md \
			-o -name lock \) -print 2>"$GC_ERR")
	else
		hit=$(cd "$1" && find . \( -name .git -o -name .gh-pr-review-state -o -name .gh-pr-review-pr -o -name pr.json \
			-o -name loop-check.md -o -name lock \) -print 2>"$GC_ERR")
	fi || {
		printf '%s could not be searched: %s\n' "$1" "$(gc_why "$(cat "$GC_ERR")")"
		return 0
	}
	[[ -n "$hit" ]] || return 1
	hit=${hit%%$'\n'*}
	printf '%s is not what a run writes there\n' "$1/${hit#./}"
}

# Prints why the PR's state folder <dir>, in <state_root> (GC_ROOT), is not one --purge may remove, and succeeds, when a
# folder on its path below <state_root>, <dir> included, is a symlink or not a folder.
gc_path_bad() { # <dir>
	local d=$1
	while [[ "$d" == "$GC_ROOT/"* ]]; do
		if [[ -L "$d" || ! -d "$d" ]]; then
			printf '%s\n' "$d is a symlink, or not a folder"
			return 0
		fi
		d=${d%/*}
	done
	return 1
}

# True when the PR's folder <dir> shows it is the tool's, for --purge: it holds the PR's marker .gh-pr-review-pr or
# pr.json, files and not symlinks, or a run-, preview- or round- folder (gc_artifact). Nothing else is: the state
# folder's marker only says the tool wrote somewhere in it, and GH_PR_REVIEW_STATE=. may hold folders of yours of that
# shape; a run made before the markers may have left only loop-check.md, which a file of yours may be too.
gc_owned() { # <dir>
	local e
	for e in "$1/.gh-pr-review-pr" "$1/pr.json"; do
		[[ ! -f "$e" || -L "$e" ]] || return 0
	done
	for e in "$1"/*; do
		[[ ! -d "$e" ]] || ! gc_artifact "$e" || return 0
	done
	return 1
}

# True when taking the lock <lock> (checked by gc_lock_check) takes it over, and so claims and then removes the empty
# <lock>.takeover that is there: the lock holds a PID (of a run that is gone).
gc_takeover_ends() { # <lock>
	[[ -d "$1.takeover" && ! -L "$1.takeover" && -z "$(ls -A "$1.takeover" 2>/dev/null)" ]] &&
		[[ "$(cat "$1/pid" 2>/dev/null || true)" =~ ^[0-9]+$ ]]
}

# What --purge would do with the PR's state folder <dir>, the same for --dry-run and the run, read only. Fails, with why
# in GC_LEFT, when it may not be removed: nothing in it shows it is the tool's (gc_owned), a folder on its path below
# the state folder is a symlink (gc_path_bad), it overlaps the clone <clone> or its .reviews, it can't be read, changed
# and searched, or, left empty, the folder it is in can't be changed. Else sets GC_KEEP to what would stay in it (names,
# comma-separated): anything but what runs make (gc_artifact) and the PR's lock (released; with --dry-run, also a
# lock.takeover that taking it over ends).
gc_purge_plan() { # <dir> <clone>
	local e why
	GC_KEEP=""
	if ! gc_owned "$1"; then
		GC_LEFT="the state folder was left as it is: nothing in it shows it is the tool's (.gh-pr-review-pr, pr.json or a"
		GC_LEFT+=" run folder)"
		return 1
	fi
	if why=$(gc_path_bad "$1"); then
		GC_LEFT="the state folder was left as it is: $why"
		return 1
	fi
	if [[ -n "$2" ]] && { paths_overlap "$1" "$2" || paths_overlap "$1" "$2.reviews"; }; then
		GC_LEFT="the state folder was left as it is: it overlaps the clone $2 or its .reviews"
		return 1
	fi
	if [[ ! -r "$1" || ! -w "$1" || ! -x "$1" ]]; then
		GC_LEFT="the state folder was left as it is: $1 can't be read, changed and searched"
		return 1
	fi
	# Every run folder first, before anything is deleted: one that may hold what is not the run's leaves all.
	for e in "$1"/*; do
		[[ -d "$e" && ! -L "$e" ]] || continue
		gc_artifact "$e" || continue
		if why=$(gc_run_foreign "$e"); then
			GC_LEFT="the state folder was left as it is: $why"
			return 1
		fi
	done
	for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[[ -e "$e" || -L "$e" ]] || continue
		! gc_artifact "$e" || continue
		[[ "$e" != "$1/lock" ]] || continue
		[[ $GC_DRY == false || "$e" != "$1/lock.takeover" ]] || ! gc_takeover_ends "$1/lock" || continue
		GC_KEEP="${GC_KEEP:+$GC_KEEP, }${e##*/}"
	done
	if [[ -z "$GC_KEEP" ]] && [[ ! -w "${1%/*}" || ! -x "${1%/*}" ]]; then
		GC_LEFT="the state folder was left as it is: ${1%/*} can't be changed, so it can't be removed from there"
		return 1
	fi
}

# Deletes <path>, a run's file or folder in the PR's state folder (rm -rf); fails, saying so in GC_LEFT, when rm can't.
gc_rm() { # <path>
	rm -rf -- "$1" && return 0
	GC_LEFT="could not remove $1, so the rest of the state folder was left"
	return 1
}

# --purge: removes the PR's state folder <dir>. gc_pr found it as <state_root>/<host>/<owner>/<repo>/<N>, its names
# those of a PR (pr_key), N a number; the checks of gc_purge_plan pass, else nothing in it is removed. With --dry-run,
# says what the run would do, from that plan. While the PR's lock is held, it deletes what runs put there (gc_artifact):
# pr.json, loop-check.md (and their temporary files), the run-, round- and preview- folders, and the PR's marker;
# pr.json and the marker last, so a failure before keeps what a retry needs. Then it releases the lock, and removes the
# folder with rmdir, so it stays when it holds anything else (a file of yours, a lock a run took since), and so does
# that; then the <repo>, <owner> and <host> folders, when empty. Never the state folder itself. A folder that rmdir
# can't remove otherwise is a failure (gc_rmdir).
gc_purge() { # <dir> <clone>
	local d e left="" rc child
	gc_purge_plan "$1" "$2" || return 0
	if [[ $GC_DRY == true ]]; then
		if [[ -n "$GC_KEEP" ]]; then
			gc_done "the state folder's runs and pr.json"
			GC_DONE="$GC_DONE; would keep the state folder $1: it holds other files ($GC_KEEP)"
			return 0
		fi
		gc_done "the state folder $1"
		# The folders above it, each when it is all it would hold, as gc_rmdir would find them.
		child=$1
		d=${1%/*}
		while [[ "$d" == "$GC_ROOT/"* && "$(ls -A "$d" 2>/dev/null)" == "${child##*/}" ]]; do
			if [[ ! -w "${d%/*}" || ! -x "${d%/*}" ]]; then
				GC_LEFT="could not remove the folder $d: Permission denied"
				return 0
			fi
			child=$d
			d=${d%/*}
		done
		return 0
	fi
	# pr.json and the PR's marker last: a failure before keeps what a retry needs.
	for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[[ "$e" != "$1/pr.json" && "$e" != "$1/.gh-pr-review-pr" ]] || continue
		gc_artifact "$e" || continue
		gc_rm "$e" || return 0
	done
	! gc_artifact "$1/pr.json" || gc_rm "$1/pr.json" || return 0
	! gc_artifact "$1/.gh-pr-review-pr" || gc_rm "$1/.gh-pr-review-pr" || return 0
	GC_PR_LOCK=""
	lock_release "$1/lock" || {
		GC_LEFT="the state folder's runs and pr.json were removed, but not its lock: $1/lock"
		return 0
	}
	rc=0
	gc_rmdir "$1" || rc=$?
	if [[ $rc != 0 ]]; then
		gc_done "the state folder's runs and pr.json"
		[[ $rc == 1 ]] || return 0
		for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
			[[ ! -e "$e" && ! -L "$e" ]] || left="${left:+$left, }${e##*/}"
		done
		GC_DONE="$GC_DONE; kept the state folder $1: it holds other files ($left)"
		return 0
	fi
	gc_done "the state folder $1"
	d=${1%/*}
	while [[ "$d" == "$GC_ROOT/"* ]]; do
		gc_rmdir "$d" || break
		d=${d%/*}
	done
}

# Prints the PR's line and counts it: kept (open), removed (or would remove), skipped (GC_SKIP), or failed (GC_LEFT).
gc_report() { # <label> <status> <state> [<reason>]
	local state=${3:+ ($3)}
	case "$2" in
	kept)
		GC_KEPT=$((GC_KEPT + 1))
		echo "$1: kept$state"
		;;
	skipped)
		GC_SKIPPED=$((GC_SKIPPED + 1))
		echo "$1: skipped$state: $4"
		;;
	failed)
		GC_FAILED=$((GC_FAILED + 1))
		GC_RC=1
		if [[ -z "$GC_DONE" ]]; then
			echo "$1: failed$state: $4"
		elif [[ $GC_DRY == true ]]; then
			echo "$1: failed$state: $4; would remove $GC_DONE"
		else
			echo "$1: failed$state: $4; removed $GC_DONE"
		fi
		;;
	removed)
		GC_REMOVED=$((GC_REMOVED + 1))
		if [[ $GC_DRY == true ]]; then
			echo "$1: would remove$state: ${GC_DONE:-nothing to remove}"
		else
			echo "$1: removed$state: ${GC_DONE:-nothing to remove}"
		fi
		;;
	esac
}

# Cleans up the PR whose state folder is <dir>, <state_root>/<host>/<owner>/<repo>/<N> (gc_walk), and prints its line
# (gc_report). A folder whose names are not a PR's is passed over; so is one without pr.json, except with --purge when
# it is the tool's (gc_owned), and is then refused, before its lock is taken, when a folder on its path is a
# symlink. The PR's state comes from gh, with the account that -u names, else pr.json's `user` (the run's -u or
# GH_PR_REVIEW_USER), else GH_PR_REVIEW_USER, selected as the run does (use_gh_user). An open PR is kept. A merged or
# closed one is cleaned up under its lock (the one a review of the PR holds), and then the clone's lock for it
# (gc_clone): a PR either lock of which a live run holds is skipped. A state that can't be read is a skip, and an error
# (exit 1).
gc_pr() { # <dir>
	local dir=$1 rel host owner repo n key label user="" state pid err clone="" saved=""
	rel=${dir#"$GC_ROOT/"}
	IFS=/ read -r host owner repo n <<<"$rel"
	key=$(pr_key "$host" "$owner" "$repo" "$n" 2>/dev/null) && [[ "$key" == "$rel" ]] || return 0
	label="$host/$owner/$repo#$n"
	GC_DONE="" GC_LEFT="" GC_SKIP="" GC_WT=""
	PR_STATE_DIR=$dir
	if [[ -e "$dir/pr.json" || -L "$dir/pr.json" ]]; then
		if ! user=$(pr_json_get user 2>&1); then
			gc_report "$label" failed "" "$(gc_why "$user")"
			return 0
		fi
	elif [[ $GC_PURGE == false ]] || ! gc_owned "$dir"; then
		return 0
	fi
	[[ -z "$GC_USER" ]] || user=$GC_USER
	[[ -n "$user" ]] || user=${GH_PR_REVIEW_USER:-}
	if ! state=$( (use_gh_user "$user" && gh pr view "$n" --repo "$host/$owner/$repo" --json state --jq .state) \
		2>"$GC_ERR"); then
		err=$(sed -e '/^[[:space:]]*$/d' -e 's/^Error: //' "$GC_ERR" | paste -sd ';' - | sed 's/;/; /g')
		GC_RC=1
		gc_report "$label" skipped "" "could not read its state: ${err:-gh failed}"
		return 0
	fi
	case "$state" in
	OPEN)
		gc_report "$label" kept open
		return 0
		;;
	MERGED) state=merged ;;
	CLOSED) state=closed ;;
	*)
		GC_RC=1
		gc_report "$label" skipped "" "could not read its state: gh answered '$state'"
		return 0
		;;
	esac
	if pid=$(gc_holder "$dir/lock"); then
		gc_report "$label" skipped "$state" "a review of it is running (pid $pid)"
		return 0
	fi
	# Without pr.json, there is nothing but the state folder to remove: its path is checked before its lock is taken.
	if [[ ! -e "$dir/pr.json" && ! -L "$dir/pr.json" ]] && err=$(gc_path_bad "$dir"); then
		gc_report "$label" failed "$state" "the state folder was left as it is: $err"
		return 0
	fi
	if ! err=$(gc_lock "$dir/lock" 2>&1); then
		[[ $GC_DRY == true || -z "$err" ]] || printf '%s\n' "$err" >&2
		if pid=$(gc_holder "$dir/lock"); then
			gc_report "$label" skipped "$state" "a review of it is running (pid $pid)"
		else
			gc_report "$label" failed "$state" "could not take its lock: $(gc_why "$err")"
		fi
		return 0
	fi
	[[ $GC_DRY == true || -z "$err" ]] || printf '%s\n' "$err" >&2
	[[ $GC_DRY == true ]] || GC_PR_LOCK="$dir/lock"
	# Read under the lock: a run may have changed them since.
	if [[ -e "$dir/pr.json" || -L "$dir/pr.json" ]]; then
		if ! clone=$(pr_json_get clone 2>&1) || ! saved=$(pr_json_get worktree 2>&1); then
			GC_LEFT="$(gc_why "$clone$saved")"
		fi
	fi
	if [[ -n "$GC_LEFT" ]]; then
		:
	elif [[ -n "$clone" ]]; then
		gc_clone "$clone" "$key" "$saved"
	elif [[ -n "$saved" ]]; then
		GC_LEFT="the worktree $saved was left as it is: pr.json names no clone for it"
	fi
	if [[ -z "$GC_LEFT" && -z "$GC_SKIP" && $GC_PURGE == true ]]; then
		gc_purge "$dir" "$clone"
	fi
	if [[ -n "$GC_PR_LOCK" ]]; then
		GC_PR_LOCK=""
		lock_release "$dir/lock" || GC_LEFT="${GC_LEFT:+$GC_LEFT; }could not release its lock $dir/lock"
	fi
	if [[ -n "$GC_LEFT" ]]; then
		gc_report "$label" failed "$state" "$GC_LEFT"
	elif [[ -n "$GC_SKIP" ]]; then
		gc_report "$label" skipped "$state" "$GC_SKIP"
	else
		gc_report "$label" removed "$state"
	fi
}

# Cleans up each folder <depth> levels below <dir> (gc_pr): with <state_root> and 4, each <host>/<owner>/<repo>/<N>,
# names that start with a dot included (a repo named .github), never . or ..; gc_pr checks they are a PR's.
gc_walk() { # <dir> <depth>
	local e
	for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[[ -d "$e" ]] || continue
		if [[ $2 == 1 ]]; then
			gc_pr "$e" || true
		else
			gc_walk "$e" $(($2 - 1))
		fi
	done
	return 0
}

# Releases the locks gc holds, on exit, and removes its temporary files.
gc_exit() {
	[[ -z "${GC_CLONE_LOCK:-}" ]] || lock_release "$GC_CLONE_LOCK" || true
	[[ -z "${GC_PR_LOCK:-}" ]] || lock_release "$GC_PR_LOCK" || true
	[[ -z "${GC_ERR:-}" ]] || rm -f "$GC_ERR"
}

# gh pr-review gc [--dry-run] [--purge] [-u <login>]: one line per PR folder in the state folder, then a total. Exits
# 1 when a PR failed (something was left that should have gone: a check refused it, or git or rm failed) or its state
# could not be read; 0 otherwise, also when PRs were skipped because a review of them is running or their clone is not
# there.
cmd_gc() {
	local total prs
	GC_DRY=false GC_PURGE=false GC_USER="" GC_PR_LOCK="" GC_CLONE_LOCK="" GC_ERR="" GC_RC=0
	GC_REMOVED=0 GC_KEPT=0 GC_SKIPPED=0 GC_FAILED=0
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--dry-run) GC_DRY=true ;;
		--purge) GC_PURGE=true ;;
		-u | --user)
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --user requires a gh login" >&2
				return 1
			}
			GC_USER=$2
			shift
			;;
		-h | --help)
			gc_usage
			return 0
			;;
		*)
			echo "Unknown option for gc: $1" >&2
			gc_usage >&2
			return 1
			;;
		esac
		shift
	done
	GC_ROOT=$(state_root)
	trap gc_exit EXIT
	GC_ERR=$(mktemp)
	gc_walk "$GC_ROOT" 4
	total=$((GC_REMOVED + GC_KEPT + GC_SKIPPED + GC_FAILED))
	if [[ $total == 0 ]]; then
		echo "No PRs in $GC_ROOT."
		return 0
	fi
	prs=PRs
	[[ $total != 1 ]] || prs=PR
	if [[ $GC_DRY == true ]]; then
		printf 'Dry run, nothing was changed. %s %s: %s would be removed' "$total" "$prs" "$GC_REMOVED"
	else
		printf '%s %s: %s removed' "$total" "$prs" "$GC_REMOVED"
	fi
	printf ', %s kept, %s skipped, %s failed.\n' "$GC_KEPT" "$GC_SKIPPED" "$GC_FAILED"
	return "$GC_RC"
}
