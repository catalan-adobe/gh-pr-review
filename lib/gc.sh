#!/usr/bin/env bash
# gh pr-review gc: removes the review worktrees and private refs of merged and closed PRs. Functions only.
# Uses state_root, lock_state, lock_check, lock_take, lock_release, path_absent, dir_holds and pr_json_get
# (lib/state.sh), rgit, clone_root and git_dir_of (lib/clones.sh), pr_key, pr_refs, owned_worktree, reviews_check,
# clone_lock, clone_lock_check, missing_path, path_within, paths_overlap and REVIEW_REFLOG (lib/worktree.sh), and
# use_gh_user (lib/common.sh).
#
# The run's settings and results are globals: GC_DRY, GC_USER and GC_ROOT; the locks held (GC_PR_LOCK, GC_CLONE_LOCK),
# released on exit; its temporary file (GC_ERR); and, for the PR at hand, GC_DONE (what was removed), GC_LEFT (why
# something was left: a failure) and GC_SKIP (why the PR was skipped, not an error). The PR's state folder, its review
# history, is never removed.

gc_usage() {
	echo "Usage: gh pr-review gc [--dry-run] [-u <login>]"
	echo "Removes the review worktree and the private refs of each merged or closed PR in the state folder. The PR's"
	echo "state folder (its review history) stays."
	echo "  --dry-run   print what it would do, and change nothing"
	echo "  -u <login>  the gh account that reads the PRs' states, a login of each PR's host (default: the one in the"
	echo "              PR's pr.json, else GH_PR_REVIEW_USER, else the active one)"
}

# The first error line of a message (else its first line), without its "Error: ": a lock taken over prints a note
# first.
gc_why() { # <text>
	local line
	line=$(grep -m1 '^Error: ' <<<"$1") || line=${1%%$'\n'*}
	printf '%s\n' "${line#Error: }"
}

# Prints the PID of the live process that holds the lock folder <lock> (lock_state); fails when none does (no lock, no
# PID, or a PID that is gone).
gc_holder() { # <lock>
	local state
	state=$(lock_state "$1")
	[[ "$state" == "live "* ]] && printf '%s\n' "${state#live }"
}

# Takes the lock folder <lock> for gc (lock_take), or, with --dry-run, checks that it could, changing nothing
# (lock_check). Fails, printing why, as they do.
gc_lock() { # <lock>
	if [[ $GC_DRY == true ]]; then
		lock_check "$1" "review of this PR"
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

# Prints every line of <list> (commit IDs), on one line, comma-separated: each one is needed to keep it.
gc_all() { # <list>
	local line list=""
	while IFS= read -r line; do
		list="${list:+$list, }$line"
	done <<<"$1"
	printf '%s\n' "$list"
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
# fsmonitor are off (rgit), and so is the untracked cache. A file's stat data is checked in full, its ctime too: with
# core.checkStat=minimal or core.trustctime=false, an edit that keeps a file's size and mtime is not seen. <git> is the
# options that place the repository, if any. Fails when git can't tell.
gc_status() { # <dir> [<git>...]
	local dir=$1
	shift
	rgit --no-optional-locks -c core.checkStat=default -c core.trustctime=true -c core.untrackedCache=false -C "$dir" \
		"$@" status --porcelain --untracked-files=all --ignored --ignore-submodules=none
}

# Prints the files of the checkout <dir> whose index entry tells git status not to look at them, one per line, each
# with its flag: assume-unchanged (git update-index --assume-unchanged, or a checkout made with core.ignoreStat=true)
# or skip-worktree (sparse checkout, or git update-index --skip-worktree). An edit to one is not in the status. Read as
# gc_status reads the index. Fails when git can't tell.
gc_flagged() { # <dir> [<git>...]
	local dir=$1 list
	shift
	list=$(rgit --no-optional-locks -C "$dir" "$@" ls-files -v) || return 1
	sed -n -e 's/^[Ss] /skip-worktree /p' -e 's/^[a-z] /assume-unchanged /p' <<<"$list"
}

# Prints the .git below the checkout <dir> that git would find, one per line, relative to <dir>: for each folder below
# it, symlinks not followed and its own .git left out, whether <dir>/.git is there, asked of the file system as git
# asks it, not matched by name. So a .git spelled otherwise that the file system takes for it is found too: .GIT on a
# case-insensitive volume, or a name that differs in Unicode normalization or by a code point HFS+ ignores. One sh per
# batch of folders, not per folder. Fails, find's error on stderr, when a folder can't be searched.
gc_nested() { # <dir>
	# shellcheck disable=SC2016 # expanded by sh
	(cd "$1" && find . -mindepth 1 -path ./.git -prune -o -type d -exec sh -c '
		for d; do
			if [ -e "$d/.git" ] || [ -L "$d/.git" ]; then printf "%s\n" "${d#./}/.git"; fi
		done' sh {} +)
}

# Prints the path of each submodule of the checkout <dir> (a gitlink, mode 160000, in its index) whose folder holds
# anything (dir_holds), or is not a folder (a file, a symlink), one per line, shell-quoted (%q: a path with a newline
# stays on its line, and a path that is a newline is not an empty line). A submodule that is not checked out is an
# empty folder: git status does not look in it, and neither does git worktree remove, so a file put there would go
# with the worktree. One that is checked out has a .git (gc_nested). Its index read as gc_flagged reads it. Fails,
# saying why on stderr, when git can't list the index or a folder can't be listed.
gc_gitlinks() { # <dir> [<git>...]
	local dir=$1 e path rc
	shift
	rgit --no-optional-locks -C "$dir" "$@" ls-files -s -z | while IFS= read -r -d '' e; do
		[[ "$e" == "160000 "* ]] || continue
		e=${e#*$'\t'}
		path="$dir/$e"
		if [[ -L "$path" ]] || [[ -e "$path" && ! -d "$path" ]]; then
			printf '%q\n' "$e"
		elif [[ -d "$path" ]]; then
			rc=0
			dir_holds "$path" || rc=$?
			[[ $rc != 2 ]] || exit 1
			[[ $rc != 0 ]] || printf '%q\n' "$e"
		fi
	done
}

# Prints the operations in progress in the checkout <dir>, one per line, by the files git keeps for them in its own git
# folder <gitdir>: a rebase (rebase-merge, rebase-apply, also git am's), a merge, cherry-pick or revert (MERGE_HEAD,
# CHERRY_PICK_HEAD, REVERT_HEAD, sequencer), a bisect (BISECT_LOG). Their state would go with the worktree.
gc_operations() { # <gitdir>
	local f
	for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD sequencer BISECT_LOG; do
		[[ ! -e "$1/$f" && ! -L "$1/$f" ]] || printf '%s\n' "$f"
	done
}

# Prints the path of the worktree whose git folder is <admin> (<common>/worktrees/<id>), as its gitdir file names it
# (<path>/.git, absolute, or relative to <admin>), symlinks resolved (missing_path), as git lists it. Fails when that
# file can't be read, or the path placed.
gc_admin_path() { # <admin>
	local p
	[[ -f "$1/gitdir" ]] && p=$(cat "$1/gitdir" 2>/dev/null) || return 1
	[[ "$p" == */.git ]] || return 1
	[[ "$p" == /* ]] || p="$1/$p"
	missing_path "${p%/.git}"
}

# True when the worktree whose git folder is <admin> (<common>/worktrees/<id>) is one gc leaves, so that its HEAD
# keeps commits: its path (gc_admin_path) is not in the tool's folder <reviews> (path_within: by identity where the
# folders are there). One in <reviews> is a review worktree, which a gc of another PR may be removing now; one whose
# path can't be read or placed may be one too: neither counts.
gc_kept_worktree() { # <admin> <reviews>
	local p
	p=$(gc_admin_path "$1") || return 1
	! path_within "$p" "$2"
}

# Prints the commits that the linked worktree whose git folder is <gitdir> alone names, one per line, read through that
# folder (git --git-dir), so also when the worktree's folder is gone: removing it deletes its HEAD, its HEAD's reflog
# and its own refs (refs/worktree/*, refs/bisect/*, refs/rewritten/*) with their reflogs, and then nothing keeps them.
# Each commit those name, in an entry's old and new value, must be in the history of what gc leaves, read from the
# common git folder <common> (so the worktree's own refs are not among them): every ref but the private refs of every PR
# (refs/pr-review/: this gc deletes this PR's, a gc of another PR may be deleting theirs now) and symbolic refs (one may
# point there; the ref it points at counts for itself); the main worktree's HEAD; and the HEAD of each other worktree
# that is not a review worktree, in the tool's folder <reviews> (gc_kept_worktree: a gc of another PR may be removing it
# now). Not asked about: the PR heads the run checked out there (review_worktree), which are the commit it made the
# worktree at, <made> (pr.json's worktree_sha: git worktree add writes no message, nor any entry in a bare clone), and
# the new value of an entry with the run's message (REVIEW_REFLOG): a --no-post run's head, force-pushed away since, is
# in no ref. Any other entry's commit, the first one's too, may be one of yours, even one that git worktree add made (a
# worktree made again at that path, from a branch of yours since deleted): a worktree an earlier version made, with no
# <made>, is removed only when each such commit is in a ref that stays. An object that is gone is not asked about either
# (git cat-file says it is missing): there is nothing left to lose. One that is not a commit (a tag, a tree, a blob on a
# ref of the worktree) is printed too. The reflogs are read from their files. Fails, saying why on stderr, when git
# can't tell, or the repository keeps its refs in another format than files (reftable).
gc_commits() { # <gitdir> <common> <reviews> <made>
	local gitdir=$1 common=$2 reviews=$3 made=$4 format named="" out list commits="" other=() e
	# shellcheck disable=SC2016 # expanded by awk
	local read_log='{ t = index($0, "\t"); msg = t ? substr($0, t + 1) : ""
		if ($1 ~ /^[0-9a-f]+$/ && $1 !~ /^0+$/) print "n " $1
		if ($2 !~ /^[0-9a-f]+$/ || $2 ~ /^0+$/) next
		if (head && msg == mark) print "x " $2; else print "n " $2 }'
	format=$(rgit --git-dir="$gitdir" config --get extensions.refstorage) || format=files
	if [[ "$format" != files ]]; then
		echo "its refs are kept as $format, whose reflogs gc does not read" >&2
		return 1
	fi
	# Only an object ID: pr.json is a file of the run's, but may have been edited.
	[[ ! "$made" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || named="x $made"$'\n'
	out=$(rgit --git-dir="$gitdir" rev-parse --verify --quiet HEAD | sed 's/^/n /') || out=""
	named+=$out
	if [[ -e "$gitdir/logs/HEAD" ]]; then
		out=$(awk -v head=1 -v mark="$REVIEW_REFLOG" "$read_log" "$gitdir/logs/HEAD") || return 1
		named+=$'\n'$out
	fi
	if [[ -e "$gitdir/logs/refs" ]]; then
		out=$(find "$gitdir/logs/refs" -type f -exec awk -v head=0 "$read_log" {} +) || return 1
		named+=$'\n'$out
	fi
	out=$(rgit --git-dir="$gitdir" for-each-ref --format='n %(objectname)' refs/worktree refs/bisect refs/rewritten) ||
		return 1
	named+=$'\n'$out
	# Each once, in their order, but the PR heads the run checked out.
	list=$(awk '$1 == "x" { x[$2] = 1; next } !($2 in n) { n[$2] = 1; o[++k] = $2 }
		END { for (i = 1; i <= k; i++) if (!(o[i] in x)) print o[i] }' <<<"$named") || return 1
	[[ -n "$list" ]] || return 0
	list=$(rgit --git-dir="$gitdir" cat-file --batch-check='%(objectname) %(objecttype)' <<<"$list") || return 1
	while read -r e; do
		case "$e" in
		*" commit") commits+="${e%% *}"$'\n' ;;
		*" missing") ;;
		*) printf '%s\n' "${e%% *}" ;;
		esac
	done <<<"$list"
	[[ -n "$commits" ]] || return 0
	for e in "$common"/worktrees/*; do
		[[ -d "$e" && ! "$e" -ef "$gitdir" ]] || continue
		! gc_kept_worktree "$e" "$reviews" || other+=("^worktrees/${e##*/}/HEAD")
	done
	out=$(rgit --git-dir="$common" for-each-ref --format='%(objectname) %(refname) %(symref)') || return 1
	list=$(
		printf '%s' "$commits"
		echo "^main-worktree/HEAD"
		[[ ${#other[@]} == 0 ]] || printf '%s\n' "${other[@]}"
		awk '$2 !~ /^refs\/pr-review\// && $3 == "" { print "^" $1 }' <<<"$out"
	)
	list=$(rgit --git-dir="$common" rev-list --ignore-missing --stdin <<<"$list") || return 1
	[[ -n "$list" ]] || return 0
	# The commits it names that are lost with it, in their order.
	printf '%s\n--\n%s' "$list" "$commits" | awk '$0 == "--" { s = 1; next } !s { u[$0] = 1; next } $0 in u'
}

# Prints why the checkout <dir> may hold what is not the tool's, and fails: 1 when it does (it is not clean, git status
# does not look at some of its files, it holds another checkout, an operation is in progress, or it alone names
# commits), 2 when that can't be told. Succeeds, printing nothing, when all it holds is its files as git has them and
# the PR heads the run checked out: git status prints nothing (gc_status), no file is flagged so that git status does
# not look at it (gc_flagged), no folder below it has a .git that git would find but its own at its top (gc_nested),
# the folder of each submodule that is not checked out is empty (gc_gitlinks), no rebase, merge, cherry-pick, revert or
# bisect is in progress (gc_operations), and every commit that it alone names is one of those heads or in what gc
# leaves (gc_commits). git status never lists a .git: a clone or a worktree of yours checked out over files the
# checkout tracks adds nothing else that it sees, and its history would go with the folder; nor does it look in such a
# submodule's folder. <dir> is a linked worktree, <reviews> the tool's folder it is in. <made> is the commit the run
# made it at (pr.json's worktree_sha), if known. <git> is the options that place the repository, if any.
gc_disposable() { # <dir> <reviews> <made> [<git>...]
	local dir=$1 reviews=$2 made=$3 out gitdir common
	shift 3
	if ! out=$(gc_status "$dir" "$@" 2>&1); then
		printf 'git could not read its status: %s\n' "$(gc_why "$out")"
		return 2
	fi
	if [[ -n "$out" ]]; then
		printf 'it is not clean (%s)\n' "$(gc_entries "$out")"
		return 1
	fi
	if ! out=$(gc_flagged "$dir" "$@" 2>&1); then
		printf 'git could not list its files: %s\n' "$(gc_why "$out")"
		return 2
	fi
	if [[ -n "$out" ]]; then
		printf 'it has files that git status does not look at (%s)\n' "$(gc_entries "$out")"
		return 1
	fi
	if ! out=$(gc_nested "$dir" 2>"$GC_ERR"); then
		out=$(gc_why "$(cat "$GC_ERR")")
		printf "it could not be searched for another checkout's .git: %s\n" "${out#find: }"
		return 2
	fi
	if [[ -n "$out" ]]; then
		printf "it holds another checkout's .git, which git status does not show (%s)\n" "$(gc_entries "$out")"
		return 1
	fi
	if ! out=$(gc_gitlinks "$dir" "$@" 2>&1 >"$GC_ERR"); then
		printf 'the folders of its submodules could not be listed: %s\n' "$(gc_why "$out")"
		return 2
	fi
	# Anything printed (the file's size), not its text, says so.
	if [[ -s "$GC_ERR" ]]; then
		printf 'it holds files where a submodule is not checked out, which git status does not show (%s)\n' \
			"$(gc_entries "$(cat "$GC_ERR")")"
		return 1
	fi
	if ! gitdir=$(git_dir_of "$dir" --git-dir) || ! common=$(git_dir_of "$dir" --git-common-dir); then
		echo "git could not find its git folders"
		return 2
	fi
	gc_history "$gitdir" "$common" "$reviews" "$made"
}

# Prints why the linked worktree whose git folder is <gitdir> may hold what is not the tool's in that folder, which
# goes with it, and fails, as gc_disposable does: 1 when a rebase, merge, cherry-pick, revert or bisect is in progress
# (gc_operations) or it alone names commits (gc_commits, with <common>, <reviews> and <made>), 2 when that can't be
# told. Read through that folder, so also when the worktree's folder is gone.
gc_history() { # <gitdir> <common> <reviews> <made>
	local out
	out=$(gc_operations "$1")
	if [[ -n "$out" ]]; then
		printf 'an operation is in progress in it (%s)\n' "$(gc_entries "$out")"
		return 1
	fi
	if ! out=$(gc_commits "$1" "$2" "$3" "$4" 2>&1 >"$GC_ERR"); then
		printf 'git could not tell which commits only it names: %s\n' "$(gc_why "$out")"
		return 2
	fi
	out=$(cat "$GC_ERR")
	if [[ -n "$out" ]]; then
		printf 'it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)\n' \
			"$(gc_all "$out")"
		return 1
	fi
}

# Prints why the registration of the worktree <path> of <clone>, whose folder is gone but which git still lists, may
# hold what is not the tool's, and fails, as gc_disposable does: 1 when it does, 2 when that can't be told. The files
# went with the folder, but not its git folder, <common>/worktrees/<id>, which goes with the registration: the one
# whose gitdir file names <path> (gc_admin_path), exactly one. Its HEAD, its reflogs and its own refs are checked as a
# present worktree's are (gc_history, with <reviews> and <made>).
gc_gone() { # <clone> <path> <reviews> <made>
	local common e p admin="" n=0
	if ! common=$(git_dir_of "$1" --git-common-dir); then
		echo "git could not find the git folder of $1"
		return 2
	fi
	for e in "$common"/worktrees/*; do
		[[ -d "$e" ]] && p=$(gc_admin_path "$e") && [[ "$p" == "$2" ]] || continue
		admin=$e
		n=$((n + 1))
	done
	if [[ $n != 1 ]]; then
		echo "its git folder in $common/worktrees can't be told"
		return 2
	fi
	gc_history "$admin" "$common" "$3" "$4"
}

# Removes the PR's review worktree, <saved> in pr.json, from <clone> (a physical path) with `git worktree remove`,
# without --force. Only when every check passes: it is a worktree of the clone and git, run in it, agrees
# (owned_worktree); its physical path is where the run puts it, in the checked <reviews> (gc_shape), with no .git and no
# working tree on the way (reviews_check); it holds neither the state folder nor the PR's folder, nor is in the PR's
# folder; and all it holds is the PR's files and the PR heads the run checked out (gc_disposable): `git status`, with
# untracked and ignored files and submodule changes, prints nothing, no file is flagged so that it does not look at it,
# no folder below it has a .git but its own (gc_nested), its submodules' folders that are not checked out are empty
# (gc_gitlinks), no operation is in progress (gc_operations), and every commit that it alone names is one of those heads
# or in what gc leaves (gc_commits). So nothing that is not the tool's goes with it: another run's state folder, a
# checkout or a file of yours in it is untracked or ignored, a .git, or in a submodule's folder; a change to the PR's
# files is a change, or a flagged file; a commit made there is named by its HEAD, its reflog or its refs. git's own
# check without --force is a second net (it does not look at ignored files, and refuses a worktree that holds
# submodules). Otherwise it is left as it is, and GC_LEFT says why: for one that holds what may not be the tool's, what
# it is and the command that removes it anyway. A worktree whose folder is confirmed gone (path_absent) and that the
# clone does not list is done: nothing to remove. One that the clone still lists (deleted outside git) has that one
# registration removed, only when its path, symlinks resolved, is the one recorded, where the run puts it, with no .git
# and no working tree on the way (the same checks), and its git folder, which goes with the registration, holds no
# operation in progress and names no commit that would be lost (gc_gone); else it is left. Never `git worktree prune`:
# it would drop the registrations of the clone's other worktrees whose folders are missing (on a volume that is not
# mounted). Sets GC_WT to the worktree's physical path when it is the tool's, for gc_tidy. <made> is pr.json's
# worktree_sha (gc_disposable).
gc_worktree() { # <clone> <reviews> <pr-key> <saved> <made>
	local saved=$4 real list err why="" gone=false root rc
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
			rc=0
			why=$(gc_gone "$1" "$real" "$2" "$5") || rc=$?
			[[ $rc != 1 ]] ||
				printf -v why '%s; to remove it with them: git -C %q worktree remove --force %q' "$why" "$1" "$real"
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
		else
			rc=0
			why=$(gc_disposable "$real" "$2" "$5") || rc=$?
			if [[ $rc == 0 ]]; then
				GC_WT=$real
			elif [[ $rc == 1 ]]; then
				printf -v why '%s; to remove it with them: git -C %q worktree remove --force %q' "$why" "$1" "$real"
			fi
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
# (1) when it holds anything (dir_holds): it stays, as expected. Fails (2) when rmdir could not remove it otherwise
# (its parent is read-only…), or it can't be listed, adding why to GC_LEFT: a failure.
gc_rmdir() { # <dir>
	local err
	[[ -d "$1" ]] || return 0
	err=$(rmdir "$1" 2>&1) && return 0
	[[ -e "$1" ]] || return 0
	! dir_holds "$1" 2>/dev/null || return 1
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
		# One that holds anything (another PR's worktree) ends this walk only: the lock's path is another one.
		while [[ "$d" == "$1/"* ]]; do
			gc_rmdir "$d" || break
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

# Takes the clone's lock for the PR (clone_lock), or, with --dry-run, checks that it could, changing nothing
# (clone_lock_check). Fails, printing why, as they do.
gc_clone_lock() { # <clone> <pr-key>
	if [[ $GC_DRY == true ]]; then
		clone_lock_check "$1" "$2"
	else
		clone_lock "$1" "$2"
	fi
}

# Cleans up the PR in the clone that pr.json names, <clone>: under the clone's lock for the PR (gc_clone_lock, which
# checks <clone>.reviews first; with --dry-run, that it could be taken), removes its review worktree <saved>
# (gc_worktree) and then, unless the worktree was left, its refs (gc_refs), releases the lock, then removes the folders
# left empty (gc_tidy). A clone that is not there (deleted, or on a volume that is not mounted) is a skip; a path that
# is not a clone's top folder, or a .reviews that is not the tool's, leaves all. <made> is pr.json's worktree_sha.
gc_clone() { # <clone> <pr-key> <saved> <made>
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
	gc_worktree "$clone" "$reviews" "$2" "$3" "$4"
	# A worktree left leaves the PR as it is: its refs stay with it, so a later gc can finish both.
	[[ -n "$GC_LEFT" ]] || gc_refs "$clone" "$2"
	[[ $GC_DRY == false ]] || return 0
	GC_CLONE_LOCK=""
	lock_release "$lock" || GC_LEFT="${GC_LEFT:+$GC_LEFT; }could not release the clone's lock $lock"
	gc_tidy "$reviews" "$2" "$GC_WT"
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
# (gc_report). A folder whose names are not a PR's is passed over, and so is one without a pr.json that is a file, gh
# not asked: --fresh runs write none, as they leave nothing but history. The PR's state comes from gh, with the account
# that -u names, else pr.json's `user` (the run's -u or GH_PR_REVIEW_USER), else GH_PR_REVIEW_USER, selected as the run
# does (use_gh_user): a login of the PR's host, <host>. A pr.json an earlier version wrote for a PR on another host than
# github.com may hold a github.com login: when gh has no such login on the PR's host, the PR is skipped, saying so. An
# open PR is kept. A merged or closed one is cleaned up under its lock (the one a review of the PR holds), and then the
# clone's lock for it (gc_clone): a PR either lock of which a live run holds is skipped. A state that can't be read (the
# login missing on the PR's host too) is a skip, and an error (exit 1).
gc_pr() { # <dir>
	local dir=$1 rel host owner repo n key label user="" state pid err clone="" saved="" made=""
	rel=${dir#"$GC_ROOT/"}
	IFS=/ read -r host owner repo n <<<"$rel"
	key=$(pr_key "$host" "$owner" "$repo" "$n" 2>/dev/null) && [[ "$key" == "$rel" ]] || return 0
	label="$host/$owner/$repo#$n"
	GC_DONE="" GC_LEFT="" GC_SKIP="" GC_WT=""
	PR_STATE_DIR=$dir
	[[ -f "$dir/pr.json" ]] || return 0
	if ! user=$(pr_json_get user 2>&1); then
		gc_report "$label" failed "" "$(gc_why "$user")"
		return 0
	fi
	[[ -z "$GC_USER" ]] || user=$GC_USER
	[[ -n "$user" ]] || user=${GH_PR_REVIEW_USER:-}
	if ! state=$( (use_gh_user "$user" "$host" && gh pr view "$n" --repo "$host/$owner/$repo" --json state --jq .state) \
		2>"$GC_ERR"); then
		# No such login on the PR's host: use_gh_user's line names both, and gh's own line before it ("no oauth token
		# found for <host> account <login>") says it again, so that one is dropped. gh's other lines stay, before it:
		# they say why when it is something else (a config gh can't read).
		err=$(sed -e '/^[[:space:]]*$/d' -e '/^no oauth token found for /d' -e 's/^Error: //' "$GC_ERR" |
			paste -sd ';' - | sed 's/;/; /g')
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
	if ! clone=$(pr_json_get clone 2>&1) || ! saved=$(pr_json_get worktree 2>&1) ||
		! made=$(pr_json_get worktree_sha 2>&1); then
		GC_LEFT="$(gc_why "$clone$saved$made")"
	fi
	if [[ -n "$GC_LEFT" ]]; then
		:
	elif [[ -n "$clone" ]]; then
		gc_clone "$clone" "$key" "$saved" "$made"
	elif [[ -n "$saved" ]]; then
		GC_LEFT="the worktree $saved was left as it is: pr.json names no clone for it"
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

# Prints the line of the folder <dir>, met while looking for PRs, that can't be listed, and counts it: a failure (exit
# 1), never taken for an empty folder, since PRs may be in it.
gc_unlisted() { # <dir>
	GC_UNLISTED=$((GC_UNLISTED + 1))
	GC_RC=1
	echo "$1: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were" \
		"not looked at"
}

# Cleans up each folder <depth> levels below <dir> (gc_pr): with <state_root> and 4, each <host>/<owner>/<repo>/<N>,
# names that start with a dot included (a repo named .github), never . or ..; only names a PR's key can have at that
# level (pr_key: lowercase), since gc_pr passes over any other. A folder on the way, or a PR's folder, that can't be
# read and searched is named (gc_unlisted), and the others are still looked at.
gc_walk() { # <dir> <depth>
	local e re
	case "$2" in
	4) re='^[a-z0-9.:-]+$' ;;
	1) re='^[0-9]+$' ;;
	*) re='^[a-z0-9._-]+$' ;;
	esac
	for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[[ -d "$e" && "${e##*/}" =~ $re ]] || continue
		if [[ ! -r "$e" || ! -x "$e" ]]; then
			gc_unlisted "$e"
		elif [[ $2 == 1 ]]; then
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

# gh pr-review gc [--dry-run] [-u <login>]: one line per PR folder in the state folder, then a total. Exits 1 when a
# PR failed (something was left that should have gone: a check refused it, or git or rmdir failed) or its state could
# not be read; 0 otherwise, also when PRs were skipped because a review of them is running or their clone is not
# there.
cmd_gc() {
	local total prs folders
	GC_DRY=false GC_USER="" GC_PR_LOCK="" GC_CLONE_LOCK="" GC_ERR="" GC_RC=0
	GC_REMOVED=0 GC_KEPT=0 GC_SKIPPED=0 GC_FAILED=0 GC_UNLISTED=0
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--dry-run) GC_DRY=true ;;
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
	# A state folder that is not there holds no PR; one that can't be told to be there, or listed, is a failure.
	if path_absent "$GC_ROOT"; then
		echo "No PRs in $GC_ROOT."
		return 0
	fi
	if [[ -d "$GC_ROOT" && -r "$GC_ROOT" && -x "$GC_ROOT" ]]; then
		gc_walk "$GC_ROOT" 4
	else
		gc_unlisted "$GC_ROOT"
	fi
	total=$((GC_REMOVED + GC_KEPT + GC_SKIPPED + GC_FAILED))
	folders=folders
	[[ $GC_UNLISTED != 1 ]] || folders=folder
	if [[ $total == 0 ]]; then
		if [[ $GC_UNLISTED == 0 ]]; then
			echo "No PRs in $GC_ROOT."
		else
			echo "No PRs found in $GC_ROOT, but $GC_UNLISTED $folders could not be listed."
		fi
		return "$GC_RC"
	fi
	prs=PRs
	[[ $total != 1 ]] || prs=PR
	if [[ $GC_DRY == true ]]; then
		printf 'Dry run, nothing was changed. %s %s: %s would be removed' "$total" "$prs" "$GC_REMOVED"
	else
		printf '%s %s: %s removed' "$total" "$prs" "$GC_REMOVED"
	fi
	printf ', %s kept, %s skipped, %s failed' "$GC_KEPT" "$GC_SKIPPED" "$GC_FAILED"
	[[ $GC_UNLISTED == 0 ]] || printf '; %s %s could not be listed' "$GC_UNLISTED" "$folders"
	echo .
	return "$GC_RC"
}
