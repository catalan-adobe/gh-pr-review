#!/usr/bin/env bash
# Private refs per PR and the review worktree next to the clone. Functions only.
# Uses rgit, rgit_net, clone_root, git_dir_of, toplevel_of, private_mkdir, has_dotgit and dotgit_above (lib/clones.sh),
# pr_json_get, pr_json_set, lock_take and lock_check (lib/state.sh) and delta_object_id (lib/delta.sh).
#
# A PR is named by its key, <host>/<owner>/<repo>/<N> (pr_key): one clone can serve a repo and its forks, whose PR
# numbers overlap, so refs and worktree paths carry the whole key, as the state folder and its lock do.

# Prints the PR's key: <host>/<owner>/<repo>/<N>, lowercase (GitHub names are case-insensitive). A part that is
# empty, "." or "..", or holds a character a GitHub name cannot (other than ":" for a host's port), is an error.
pr_key() { # <host> <owner> <repo> <N>
	local key
	key=$(tr '[:upper:]' '[:lower:]' <<<"$1/$2/$3/$4")
	if [[ ! "$key" =~ ^[a-z0-9.:-]+/[a-z0-9._-]+/[a-z0-9._-]+/[0-9]+$ || "/$key/" == */./* || "/$key/" == */../* ]]; then
		echo "Error: not a usable PR: '$1' '$2' '$3' '$4'" >&2
		return 1
	fi
	printf '%s\n' "$key"
}

# Prints the PR's private ref folder, refs/pr-review/<key>. Where git refuses a name part in a ref (a leading ".",
# "..", a ".lock" or "." ending, a ":"), the "." is written %2E and the ":" %3A: GitHub names have no "%", so two PRs
# never share a folder (".github" gives "%2Egithub").
pr_refs() { # <pr-key>
	local enc
	if [[ ! "$1" =~ ^[a-z0-9.:-]+/[a-z0-9._-]+/[a-z0-9._-]+/[0-9]+$ ]]; then
		echo "Error: not a PR key: '$1'" >&2
		return 1
	fi
	enc=$(printf '%s\n' "$1" | sed -e 's/:/%3A/g' -e 's/\.\./.%2E/g' -e 's|^\.|%2E|' -e 's|/\.|/%2E|g' \
		-e 's|\.lock/|%2Elock/|g' -e 's|\./|%2E/|g')
	rgit check-ref-format "refs/pr-review/$enc/head" || {
		echo "Error: no ref folder for the PR: '$1'" >&2
		return 1
	}
	printf '%s\n' "refs/pr-review/$enc"
}

# Fetches the PR head and its base branch into <pr_refs>/head and …/base. It never touches the clone's branches,
# remote-tracking refs, tags, FETCH_HEAD or submodules, and runs no maintenance (rgit). A failure on a ref lock is
# retried once: git says "cannot lock ref", or, from git 2.53 (its fetch updates the refs in one batch), "reference
# already exists".
fetch_pr() { # <clone> <url> <pr-key> <base-branch> [<depth>]
	local depth=() err try refs n=${3##*/}
	refs=$(pr_refs "$3") || return 1
	if ! rgit check-ref-format "refs/heads/$4"; then
		echo "Error: not a base branch: '$4'" >&2
		return 1
	fi
	[[ -n "${5:-}" ]] && depth=(--depth "$5")
	for try in 1 2; do
		if err=$(rgit_net -C "$1" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no \
			--no-auto-maintenance ${depth[@]+"${depth[@]}"} --end-of-options "$2" \
			"+refs/pull/$n/head:$refs/head" "+refs/heads/$4:$refs/base" 2>&1); then
			return 0
		fi
		[[ "$try" == 1 && ("$err" == *lock* || "$err" == *"reference already exists"*) ]] || break
		sleep 1
	done
	printf '%s\n' "$err" >&2
	echo "Error: could not fetch PR #$n and $4 from $2" >&2
	return 1
}

# A folder name for a head branch: [A-Za-z0-9._-] only, no runs of "-", no leading "-" or ".", at most 60
# characters, and "pr" when nothing is left.
branch_slug() { # <name>
	local s
	s=$(printf '%s\n' "$1" | LC_ALL=C sed -e 's/[^A-Za-z0-9._-]/-/g' -e 's/--*/-/g' -e 's/^[-.]*//')
	s=${s:0:60}
	while [[ "$s" == *- ]]; do s=${s%-}; done
	printf '%s\n' "${s:-pr}"
}

# True when <path> is a linked worktree of <clone> (never the main one).
is_worktree_of() { # <clone> <path>
	local want line first=true
	[[ -d "$2" ]] || return 1
	want=$(cd -P "$2" && pwd -P) || return 1
	while IFS= read -r line; do
		[[ "$line" == "worktree "* ]] || continue
		if [[ "$first" == true ]]; then
			first=false
			continue
		fi
		line=${line#worktree }
		[[ -d "$line" && "$(cd -P "$line" && pwd -P)" == "$want" ]] && return 0
	done < <(rgit -C "$1" worktree list --porcelain 2>/dev/null)
	return 1
}

# <path> made absolute with its symlinks resolved, as git records a worktree's path, also when its last parts do not
# exist (they stay names). Taken part by part, from /, as the file system takes it: a symlink is entered with cd -P,
# and a ".." is the parent of the physical folder reached (a logical cd, or cutting the path's last part, takes
# "<symlink>/.." as the folder the symlink is in). Fails, printing nothing, when a symlink cannot be entered or a ".."
# follows a part that is not a folder there: where such a path leads is not known, and callers take it as a refusal.
missing_path() { # <path>
	local path=$1 cur="" rest="" part
	[[ "$path" == /* ]] || path="$PWD/$path"
	while [[ -n "$path" ]]; do
		path=${path#/}
		part=${path%%/*}
		[[ "$path" == */* ]] && path=/${path#*/} || path=""
		case "$part" in
		"" | .) ;;
		..)
			[[ -z "$rest" ]] || return 1
			cur=${cur%/*}
			;;
		*)
			if [[ -n "$rest" || ! -d "$cur/$part" ]]; then
				rest="$rest/$part"
			elif [[ -L "$cur/$part" ]]; then
				cur=$(cd -P "$cur/$part" && pwd -P) || return 1
				[[ "$cur" != / ]] || cur=""
			else
				cur="$cur/$part"
			fi
			;;
		esac
	done
	cur="$cur$rest"
	printf '%s\n' "${cur:-/}"
}

# True when the existing folder <dir> is <top> or inside it, by the file system's identity of the folders (-ef), not
# by their paths: on a case-insensitive file system (macOS's default) …/BugFix and …/bugfix are one folder, and pwd -P
# keeps the spelling it was given. <dir> is a physical path (pwd -P): each folder above it is its real parent.
dir_within() { # <dir> <top>
	local d=$1
	while :; do
		[[ ! "$d" -ef "$2" ]] || return 0
		[[ -n "$d" && "$d" != / ]] || return 1
		d=${d%/*}
		[[ -n "$d" ]] || d=/
	done
}

# True when the path <a> is <b> or inside it, both made physical by missing_path. Their strings say so when they can:
# then it is so. Otherwise by identity, of the folders that are there (dir_within). A path's last parts that are not
# there cannot hide existing data: nothing is inside a folder that is not there. So when <b> is there, <a> is in it
# when the nearest existing folder of <a> is; when <b> is not, <a> can be in it only by going through <b>'s first
# missing part, so both have the same nearest existing folder, and <a>'s missing parts start with <b>'s (as names:
# folders not made yet).
path_within() { # <a> <b>
	local ea=$1 eb=$2
	[[ "$1" != "$2" && "$1" != "$2/"* ]] || return 0
	while [[ -n "$ea" && ! -d "$ea" ]]; do ea=${ea%/*}; done
	while [[ -n "$eb" && ! -d "$eb" ]]; do eb=${eb%/*}; done
	if [[ "$eb" == "$2" ]]; then
		dir_within "${ea:-/}" "$2"
	else
		[[ "${ea:-/}" -ef "${eb:-/}" && ("${1#"$ea"}" == "${2#"$eb"}" || "${1#"$ea"}" == "${2#"$eb"}/"*) ]]
	fi
}

# True when the folders <a> and <b> are the same, or one is inside the other, symlinks resolved (missing_path) and
# compared by identity where they are there (path_within); a relative path is the current folder's. A path that
# missing_path cannot place overlaps: the callers then refuse, and nothing is made or reset.
paths_overlap() { # <a> <b>
	local a=$1 b=$2
	[[ "$a" == /* ]] || a="$PWD/$a"
	[[ "$b" == /* ]] || b="$PWD/$b"
	a=$(missing_path "$a") && b=$(missing_path "$b") || return 0
	path_within "$a" "$b" || path_within "$b" "$a"
}

# Prints the top folder of the working tree that <path>'s nearest existing folder is in, symlinks resolved; fails
# when it is in none (or <path> leads nowhere: mkdir says why).
working_tree_at() { # <path>
	local dir=$1
	while [[ ! -e "$dir" && ! -L "$dir" && "$dir" == */* ]]; do dir=${dir%/*}; done
	[[ -d "${dir:-/}" ]] && toplevel_of "${dir:-/}"
}

# True when <path> is a linked worktree of <clone> that the run may reset. A path in the clone's worktree list is not
# enough: the folder there now may be another repository (the worktree deleted outside git, a clone put in its
# place). Git, run in <path>, must agree: <path> is its top folder, its common git dir is the clone's, and its own git
# dir is the clone's worktrees/<id>, whose gitdir file points back at <path>. That backlink is relative to the
# worktrees/<id> folder when the worktree was made with relative paths (worktree.useRelativePaths, git 2.48).
owned_worktree() { # <clone> <path>
	local want common gitdir back
	[[ -d "$2" && ! -L "$2" ]] || return 1
	want=$(cd -P "$2" && pwd -P) || return 1
	is_worktree_of "$1" "$want" || return 1
	common=$(git_dir_of "$1" --git-common-dir) || return 1
	[[ "$(toplevel_of "$want")" == "$want" && "$(git_dir_of "$want" --git-common-dir)" == "$common" ]] || return 1
	gitdir=$(git_dir_of "$want" --git-dir) || return 1
	[[ "${gitdir%/*}" == "$common/worktrees" && -f "$gitdir/gitdir" ]] || return 1
	back=$(cat "$gitdir/gitdir") || return 1
	[[ "$(cd -P "$gitdir" && cd -P "$(dirname "$back")" 2>/dev/null && pwd -P)" == "$want" ]]
}

# Checks the tool's folder <reviews> (<clone>.reviews, next to the clone's physical path) and, when given, <path> in it,
# before anything is made or changed there. <reviews> must not be a symlink, nor be or be in a working tree or a
# repository: another checkout there, or a symlink to one, would get .locks/ and worktrees in it, and its top folder
# made 0700. When it is there, it must be a folder of this user's. <path> must lead into no working tree, and nowhere
# outside <reviews> (a symlink in it to elsewhere). Git finds working trees and repositories, but says nothing of one it
# cannot read, so a .git of any kind (has_dotgit) is refused too: in <reviews>, in every folder it is in (dotgit_above),
# and in the folders on the way from <reviews> to <path>, <path> included, that are there. Says why, naming the folder,
# and fails otherwise.
reviews_check() { # <reviews> [<path>]
	local why="" outer real dir rest
	if [[ -L "$1" ]]; then
		why="it is a symlink"
	elif [[ -e "$1" && ! -d "$1" ]]; then
		why="it is not a folder"
	elif [[ -d "$1" && ! -O "$1" ]]; then
		why="it is not yours"
	elif outer=$(working_tree_at "$1"); then
		why="it is in the working tree of $outer"
		[[ "$outer" != "$1" ]] || why="it is a checkout"
	elif [[ -d "$1" ]] && git_dir_of "$1" --git-dir >/dev/null; then
		why="it is in a git repository"
	elif [[ -d "$1" ]] && has_dotgit "$1"; then
		why="it has a .git, a checkout's even when git cannot read it"
	elif dir=$(dotgit_above "$1"); then
		why="a folder it is in, $dir, has a .git, a checkout's even when git cannot read it"
	fi
	if [[ -n "$why" ]]; then
		echo "Error: $1 is not this tool's folder: $why. Nothing was made or changed in it." >&2
		echo "    Move it away (the review worktrees and locks go there), or pass --fresh." >&2
		return 1
	fi
	[[ -n "${2:-}" ]] || return 0
	if outer=$(working_tree_at "$2"); then
		echo "Error: $2 would be inside the working tree of $outer; nothing was made." >&2
		return 1
	fi
	if ! real=$(missing_path "$2"); then
		echo "Error: can't tell where $2 leads; nothing was made." >&2
		return 1
	fi
	if [[ "$real" != "$1" && "$real" != "$1/"* ]]; then
		echo "Error: $2 leads out of $1 (to $real); nothing was made." >&2
		return 1
	fi
	dir=$1 rest=${real#"$1"}
	while [[ -n "$rest" ]]; do
		rest=${rest#/}
		dir="$dir/${rest%%/*}"
		[[ "$rest" == */* ]] && rest=/${rest#*/} || rest=""
		[[ -d "$dir" ]] || break
		if has_dotgit "$dir"; then
			echo "Error: $2 is inside $dir, which has a .git, a checkout's even when git cannot read it." \
				"Nothing was made or changed there." >&2
			return 1
		fi
	done
}

# Prints the clone's lock for the PR, <clone>.reviews/.locks/<pr-key>, after the checks made before it is taken,
# read only. The PR's own lock is in the state folder, so two runs with different state folders would both hold one;
# this lock is keyed by the clone (its physical path) and the PR, so one run at a time fetches the PR's refs, resets
# its review worktree, reviews in it and pins its rounds. It is the tool's folder, not the clone's or its .git. Fails,
# saying why, when <clone>.reviews is not the tool's folder (reviews_check), when the lock and the PR's state folder
# (PR_STATE_DIR, when set) overlap, or when the folders it goes in are not there and the nearest one that is can't be
# changed and searched (private_mkdir could not make them).
clone_lock_path() { # <clone> <pr-key>
	local reviews lock dir
	pr_refs "$2" >/dev/null || return 1
	reviews="$(cd -P "$1" && pwd -P).reviews" || return 1
	lock="$reviews/.locks/$2"
	reviews_check "$reviews" "$lock" || return 1
	# The PR's state folder (GH_PR_REVIEW_STATE=<clone>.reviews/.locks) must not be the lock or hold it, nor be in it:
	# the lock and the PR's history would share one folder, which no run can take as a lock (lock_claim, lock_remove).
	if [[ -n "${PR_STATE_DIR:-}" ]] && paths_overlap "$lock" "$PR_STATE_DIR"; then
		echo "Error: the clone's lock for the PR, $lock, and the PR's state folder, $PR_STATE_DIR, overlap;" \
			"nothing was made." >&2
		echo "    Use a state folder (GH_PR_REVIEW_STATE) outside $reviews." >&2
		return 1
	fi
	dir=${lock%/*}
	if [[ ! -d "$dir" ]]; then
		while [[ ! -e "$dir" && ! -L "$dir" && "$dir" == */* ]]; do dir=${dir%/*}; done
		if [[ ! -d "${dir:-/}" || ! -w "${dir:-/}" || ! -x "${dir:-/}" ]]; then
			echo "Error: could not take the lock, as ${dir:-/} can't be changed: $lock" >&2
			return 1
		fi
	fi
	printf '%s\n' "$lock"
}

# Fails, saying why, when clone_lock could not take the clone's lock for the PR as things are: its checks
# (clone_lock_path), then the lock itself (lock_check). Read only: for a preview (gc --dry-run).
clone_lock_check() { # <clone> <pr-key>
	local lock
	lock=$(clone_lock_path "$1" "$2") || return 1
	# Its folder not made yet: nothing is there, so it is made, then taken.
	[[ ! -d "${lock%/*}" ]] || lock_check "$lock" "review of this PR"
}

# Takes the clone's lock for the PR (lock_take), after its checks (clone_lock_path), and sets CLONE_LOCK to it; the
# caller releases it (lock_release). Nothing is made or changed when a check fails.
# shellcheck disable=SC2034 # the global is the result, read by the caller
clone_lock() { # <clone> <pr-key>
	local lock
	CLONE_LOCK=""
	lock=$(clone_lock_path "$1" "$2") || return 1
	# <clone>.reviews: the known /.locks/<pr-key> stripped, not the shortest /.locks/* (a repo may be named .locks).
	private_mkdir "${lock%"/.locks/$2"}" "${lock%/*}" || return 1
	lock_take "$lock" "review of this PR" || return 1
	CLONE_LOCK=$lock
}

# Prints the warning <text> on stderr, and adds it to <file> when given (the run folder's warnings.txt), so the run
# keeps a record of it.
run_warning() { # <file> <text>
	echo "$2" >&2
	if [[ -n "$1" ]] && ! echo "$2" >>"$1"; then
		echo "Warning: could not write $1" >&2
	fi
}

# The message of the entries the run adds to a review worktree's HEAD reflog when it checks out a PR head there
# (review_worktree). git worktree add, which makes it, adds the first one, with no message (none at all from a bare
# clone, whose reflogs are off): the commit the run made it at is in pr.json instead (worktree_sha).
REVIEW_REFLOG="gh-pr-review: checkout of the PR head"

# Sets WORKTREE_DIR: the PR's review worktree, detached at <sha>. Reused when pr.json names a worktree of the clone
# (owned_worktree) in <clone>.reviews, else made at <clone>.reviews/<host>/<owner>/<repo>/<slug>/<N>. A saved worktree
# elsewhere is left as it is, with a warning. A reused worktree is reset, with a warning when it was dirty (an error,
# and no reset, when git can't tell). The warnings also go to <warnings-file> when given (the run folder's
# warnings.txt), so the run keeps a record of them. A folder in the way is never deleted. Nothing is made or changed
# when <clone>.reviews is not the tool's folder (reviews_check), or when the worktree and the PR's state folder
# (PR_STATE_DIR, when set) overlap. <clone>.reviews is made 0700, and the folders and files the run makes in it are
# this user's only (private_mkdir). Saves clone, worktree, head_branch and user (GH_USER) in pr.json, and
# worktree_sha: the commit the run made the worktree at, <sha>, when it makes it; kept when it reuses the one pr.json
# names; empty (not known) when it reuses another one. gc takes that commit for a PR head of the run's (lib/gc.sh).
# shellcheck disable=SC2034 # the global is the result, read by the caller
review_worktree() { # <clone> <pr-key> <head-branch> <sha> [<warnings-file>]
	local clone path="" saved reviews default force list real dirty msg made
	WORKTREE_DIR=""
	pr_refs "$2" >/dev/null || return 1
	delta_object_id "$4" || {
		echo "Error: not a commit ID: '$4'" >&2
		return 1
	}
	# The clone's real folder, symlinks resolved: <clone>.reviews goes next to it, never next to a symlink to it (which
	# may sit in another working tree), and never inside a working tree.
	clone=$(cd -P "$1" && pwd -P) || return 1
	if [[ "$(clone_root "$clone" || true)" != "$clone" ]]; then
		echo "Error: $clone is not the top folder of a clone." >&2
		return 1
	fi
	reviews="$(dirname "$clone")/$(basename "$clone").reviews"
	reviews_check "$reviews" || return 1
	default="$reviews/${2%/*}/$(branch_slug "$3")/${2##*/}"
	saved=$(pr_json_get worktree) || return 1
	# A worktree is reused only in .reviews, whose 0700 keeps it private: one elsewhere (made next to a symlink to the
	# clone by an earlier version) keeps the modes it was made with, which a checkout does not change.
	if [[ -n "$saved" ]] && owned_worktree "$clone" "$saved"; then
		if [[ "$(cd -P "$saved" && pwd -P)/" == "$reviews/"* ]]; then
			path="$saved"
		else
			msg='Warning: the saved review worktree %s is outside %s, so it may be readable by others; it was left as'
			msg+=' is, and not used. Remove it once you no longer need it: git -C %q worktree remove %q'
			# shellcheck disable=SC2059 # the format is msg
			printf -v msg "$msg" "$saved" "$reviews" "$clone" "$saved"
			run_warning "${5:-}" "$msg"
		fi
	elif [[ -n "$saved" && "$saved" != "$default" ]] && [[ -e "$saved" || -L "$saved" ]]; then
		echo "Note: $saved is no longer this PR's review worktree; it was left as is." >&2
	fi
	if [[ -z "$path" ]] && owned_worktree "$clone" "$default" && [[ "$(cd -P "$default" && pwd -P)/" == "$reviews/"* ]]; then
		path="$default"
	fi
	# The PR's state folder must not be in the worktree (the reset's clean would delete it), nor hold it.
	if [[ -n "${PR_STATE_DIR:-}" ]] && paths_overlap "${path:-$default}" "$PR_STATE_DIR"; then
		echo "Error: the review worktree, ${path:-$default}, and the PR's state folder, $PR_STATE_DIR, overlap;" \
			"nothing was made or reset." >&2
		echo "    Use a state folder (GH_PR_REVIEW_STATE) outside it." >&2
		return 1
	fi

	if [[ -z "$path" ]]; then
		path="$default"
		if [[ -e "$path" || -L "$path" ]]; then
			echo "Error: $path is in the way: it is not a worktree of $clone." >&2
			echo "    It was left as is. Move it away, or pass --fresh." >&2
			return 1
		fi
		# The folder is gone. When the clone still lists a worktree at this very path (deleted outside git), --force
		# replaces that one entry (not a locked one). No `git worktree prune`: the clone's other worktrees, missing
		# or not (on a volume that is not mounted), keep their registrations.
		# A folder on the way (a symlink in .reviews, a repository made there) may lead into a working tree, or out of
		# .reviews.
		reviews_check "$reviews" "$path" || return 1
		force=()
		list=$(rgit -C "$clone" worktree list --porcelain) || return 1
		real=$(missing_path "$path") || return 1
		if grep -qxF "worktree $real" <<<"$list"; then
			force=(--force)
		fi
		# Owner-only, the folders and the checked-out files: <clone>.reviews is a copy outside the clone's own folder.
		private_mkdir "$reviews" "$(dirname "$path")" || return 1
		# Absolute links: relative ones (worktree.useRelativePaths) would upgrade the clone's repositoryformatversion
		# and set extensions.relativeWorktrees in its config.
		(umask 077 && rgit_net -C "$clone" -c worktree.useRelativePaths=false worktree add --quiet --detach \
			${force[@]+"${force[@]}"} --end-of-options "$path" "$4") || return 1
		made=$4
	else
		# Reused: what pr.json says it was made at holds for the one it names only.
		made=$(pr_json_get worktree_sha) || return 1
		[[ "$path" == "$saved" ]] || made=""
		# The folders on the way to it, as for a new one: one with a .git is a checkout's, even when git cannot read it.
		reviews_check "$reviews" "$(dirname "$path")" || return 1
		# Every untracked file and submodule change, whatever the config says (status.showUntrackedFiles=no would hide
		# what clean then deletes). A status git can't give: no reset, no clean.
		if ! dirty=$(rgit -C "$path" status --porcelain --untracked-files=all --ignore-submodules=none); then
			echo "Error: could not read the status of the review worktree; it was left as is: $path" >&2
			return 1
		fi
		[[ -z "$dirty" ]] || run_warning "${5:-}" "Warning: the review worktree was dirty; resetting it: $path"
		# The tool's folder is made owner-only again (it may predate that rule, or have been changed).
		[[ ! -d "$reviews" ]] || chmod 700 "$reviews" || return 1
		# No --end-of-options: git 2.43's checkout takes it for a path. <sha> is a checked object ID, never an option.
		# The entry it adds to the worktree's HEAD reflog says the run made it (REVIEW_REFLOG): gc tells the PR heads the
		# run checked out from commits made there.
		(umask 077 && GIT_REFLOG_ACTION=$REVIEW_REFLOG rgit_net -C "$path" checkout --quiet --detach --force "$4") ||
			return 1
		rgit -C "$path" clean -fdq || return 1
	fi

	pr_json_set clone "$clone" && pr_json_set worktree "$path" && pr_json_set worktree_sha "$made" &&
		pr_json_set head_branch "$3" && pr_json_set user "${GH_USER:-}" || return 1
	WORKTREE_DIR="$path"
}

# After a post: <pr_refs>/round-<K> keeps the reviewed head, and …/round-<K>-base the round's base (default: the
# merge-base of <sha> and <pr_refs>/base), so force-pushes cannot lose them. One transaction writes both, or neither.
mark_round() { # <clone> <pr-key> <K> <sha> [<base-sha>]
	local base="${5:-}" refs
	if ! refs=$(pr_refs "$2" 2>/dev/null) || [[ ! "$3" =~ ^[0-9]+$ ]] || ! delta_object_id "$4"; then
		echo "Error: mark_round: not a PR key, round and commit ID: '$2' '$3' '$4'" >&2
		return 1
	fi
	[[ -n "$base" ]] || base=$(rgit -C "$1" merge-base "$4" "$refs/base") || return 1
	delta_object_id "$base" || {
		echo "Error: mark_round: not a commit ID: '$base'" >&2
		return 1
	}
	printf 'update %s %s\nupdate %s %s\n' "$refs/round-$3" "$4" "$refs/round-$3-base" "$base" |
		rgit -C "$1" update-ref --stdin
}

# The previous round's head and base, one per line: from <pr_refs>/round-<K> and …-base when the head ref is there
# and both refs agree with what the record knows (its head and its base, each unless empty), else the record's. The
# refs survive a force-push; a pair that disagrees is from an older history of the PR's rounds (a review deleted and
# posted again, maybe on the same head after a retarget).
round_shas() { # <dir> <pr-key> <K> <record-head> <record-base>
	local head base refs
	if refs=$(pr_refs "$2" 2>/dev/null) && [[ "$3" =~ ^[0-9]+$ ]] &&
		head=$(rgit -C "$1" rev-parse --verify --quiet "$refs/round-$3^{commit}") &&
		[[ -z "$4" || "$4" == "$head" ]] &&
		{ base=$(rgit -C "$1" rev-parse --verify --quiet "$refs/round-$3-base^{commit}") || base=$5; } &&
		[[ -z "$5" || "$5" == "$base" ]]; then
		printf '%s\n%s\n' "$head" "$base"
	else
		printf '%s\n%s\n' "$4" "$5"
	fi
}

# --fresh: a throwaway depth-50 clone at <dir>, detached at the PR head. No .reviews worktree.
fresh_checkout() { # <dir> <url> <pr-key> <base-branch>
	local refs
	refs=$(pr_refs "$3") || return 1
	rgit_net clone --quiet --depth 50 --end-of-options "$2" "$1" || return 1
	fetch_pr "$1" "$2" "$3" "$4" 50 || return 1
	rgit_net -C "$1" checkout --quiet --detach "$refs/head"
}

# --fresh only: a PR branched off more than 50 commits back has no merge-base in the shallow clone. Deepens both
# histories once, one fetch per ref: in a single fetch, git can leave one of them as shallow as it was.
fresh_deepen() { # <dir> <url> <pr-key> <base-branch>
	local refs
	refs=$(pr_refs "$3") || return 0
	rgit_net -C "$1" fetch --quiet --no-tags --no-auto-maintenance --deepen 200 --end-of-options "$2" "+refs/pull/${3##*/}/head:$refs/head" || true
	rgit_net -C "$1" fetch --quiet --no-tags --no-auto-maintenance --deepen 200 --end-of-options "$2" "+refs/heads/$4:$refs/base" || true
}

# The review's base: the merge-base of HEAD and <pr_refs>/base. Fails when there is none.
review_base() { # <dir> <pr-key>
	local refs
	refs=$(pr_refs "$2") || return 1
	rgit -C "$1" merge-base HEAD "$refs/base"
}
