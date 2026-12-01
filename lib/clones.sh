#!/usr/bin/env bash
# Find the local clone of a repo, or make a cache clone. Functions only.
# Uses config_get (lib/config.sh) and state_root, lock_take and lock_release (lib/state.sh).

# Git against a clone, with the clone's hooks off (core.fsmonitor too, a hook that core.hooksPath leaves on) and no
# automatic maintenance: a `gc --auto` (which a fetch starts) runs `git worktree prune`, which drops the registration
# of a worktree of the user's on a volume that is not mounted. The fetches also say --no-auto-maintenance. Git runs
# without the GitHub tokens of the environment (-u's, or the caller's) and with no password prompt (GIT_ASKPASS,
# SSH_ASKPASS, the terminal): no credential helper, askpass adapter or Git LFS download that git starts can read the
# token or ask for one. rgit_net adds GIT_AUTH, the per-command credential helper that the review run defines, the
# only one that gets the token (unset: no extra options, as with file:// remotes in the tests): for every command that
# may reach the network, a checkout too (Git LFS fetches the files it checks out).
rgit() {
	env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN GIT_ASKPASS= SSH_ASKPASS= \
		GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c maintenance.auto=false \
		-c gc.auto=0 "$@"
}
rgit_net() {
	rgit ${GIT_AUTH[@]+"${GIT_AUTH[@]}"} "$@"
}

# Unsets the variables that send git to another repository, index or object store than the one -C names: a caller
# (a hook, an editor's task) may export them. GIT_CONFIG too: `git config` would read that file only, so a query of
# the clone's settings (core.sparseCheckout) would miss what checkout still uses. Credential and URL config
# (GIT_CONFIG_COUNT and its pairs, GIT_ASKPASS…) stay.
# And turns replacement objects off for the whole run, pi included (pi_env passes the environment on): a refs/replace/
# ref in the clone would swap in other files under the commit ID the review reports, in the checkout, the comparisons
# and the reviewer's git.
git_env_clear() {
	unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
		GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG
	export GIT_NO_REPLACE_OBJECTS=1
}

# Makes <dir> and the folders above it that are missing readable by this user only (0700) whatever the umask, then
# makes <top> 0700 even when it was there. <top> is the tool's own top folder (<clone>.reviews, the cache folder), <dir>
# or a folder above it: what the tool puts there is a copy of a clone, which may be private (in a 0700 folder of its
# own), so it must not be readable by others outside that protection.
private_mkdir() { # <top> <dir>
	(umask 077 && mkdir -p "$2") && chmod 700 "$1"
}

# "~" and "~/x" in config paths and --clone, relative to $HOME.
expand_home() { # <path>
	# shellcheck disable=SC2088 # matching a literal ~, not expanding it
	case "$1" in
	"~") printf '%s\n' "$HOME" ;;
	"~/"*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;;
	*) printf '%s\n' "$1" ;;
	esac
}

# host/owner/repo, lowercase, for https://h(:port)/o/r(.git), git@h:o/r(.git) and ssh://git@h(:port)/o/r(.git).
# The host of an http(s) URL keeps its port, part of the web host's address, as in the key of a GitHub Enterprise host
# such as ghe.local:8443; but not the scheme's default port (443, 80). The port of an ssh or git URL is that of its
# transport, not the web host's: dropped. Anything else prints nothing and fails.
normalize_remote() { # <url>
	local url="${1%/}" host path
	if [[ "$url" =~ ^(https?|ssh|git)://([^@/]+@)?([^/:]+)(:[0-9]+)?/([^/]+/[^/]+)$ ]]; then
		host="${BASH_REMATCH[3]}"
		path="${BASH_REMATCH[5]}"
		case "${BASH_REMATCH[1]}${BASH_REMATCH[4]}" in
		https:443 | http:80 | ssh* | git*) ;;
		*) host="$host${BASH_REMATCH[4]}" ;;
		esac
	elif [[ "$url" =~ ^([^@/:]+@)?([^/:]+):/?([^/]+/[^/]+)$ ]]; then
		host="${BASH_REMATCH[2]}"
		path="${BASH_REMATCH[3]}"
	else
		return 1
	fi
	tr '[:upper:]' '[:lower:]' <<<"$host/${path%.git}"
}

# The lookup key of host/owner/repo: lowercase, the host with its port but not https's default one (the run reaches
# the host over https: GH_HOST_NAME=ghe.local:443 is ghe.local), as normalize_remote gives it for the remote
# https://<host>/<owner>/<repo>. Every comparison of a key with a remote, and every name made from a key (the cache
# clone's folder, clones.json, the config's clones map), uses it, so a key and its own remote never differ by :443.
# A key that is not host/owner/repo prints nothing and fails.
repo_key() { # <host/owner/repo>
	normalize_remote "https://$1"
}

# The host's name in everything the tool keeps about a PR on disk: the PR's state folder and lock, its key (the
# clone's lock, its refs and review worktree) and its clone, as repo_key gives the host. So ghe.local:443, ghe.local
# and GHE.local are one name, and one PR has one lock, worktree and set of round pins whichever spelling a run is
# given; ghe.local:8443 stays another host. A host that is not a name or address, with an optional port, prints
# nothing and fails.
host_key() { # <host>
	local key
	[[ "$1" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*(:[0-9]+)?$ ]] && key=$(repo_key "$1/o/r") || return 1
	printf '%s\n' "${key%/o/r}"
}

# True when some remote of the clone points at host/owner/repo (any remote name), compared as repo_key gives it. The
# host may have a port (ghe.local:8443): an http(s) remote must have the same one (normalize_remote). An ssh or
# scp-style remote names no web port (its own, if any, is the SSH server's): it matches the host without the port.
clone_matches() { # <dir> <host/owner/repo>
	local _name url remote key host unported
	key=$(repo_key "$2") || return 1
	host="${key%%/*}"
	unported="${host%%:*}/${key#*/}"
	while read -r _name url; do
		remote=$(normalize_remote "$url") || continue
		case "$url" in
		http://* | https://*) [[ "$remote" == "$key" ]] && return 0 ;;
		*) [[ "$remote" == "$unported" ]] && return 0 ;;
		esac
	done < <(rgit -C "$1" config --get-regexp '^remote\..*\.url$' 2>/dev/null || true)
	return 1
}

# The absolute path of <dir>'s --git-dir or --git-common-dir, symlinks resolved, as git run in <dir> sees it.
git_dir_of() { # <dir> --git-dir|--git-common-dir
	local d
	d=$(cd "$1" && rgit rev-parse "$2" 2>/dev/null) && [[ -n "$d" ]] || return 1
	(cd "$1" && cd "$d" && pwd -P)
}

# The top folder of the working tree <dir> is in, symlinks resolved, or nothing and a failure.
toplevel_of() { # <dir>
	local d
	d=$(cd "$1" && rgit rev-parse --show-toplevel 2>/dev/null) && [[ -n "$d" ]] || return 1
	(cd "$d" && pwd -P)
}

# Prints the main clone of the repository <dir> is in (any folder of it, a linked worktree, its .git folder): the
# main worktree's top folder, or a bare repository's folder, symlinks resolved. Fails when <dir> is in no repository
# or git, run from that folder, does not name the same repository.
clone_root() { # <dir>
	local common line main="" bare=false
	[[ -d "$1" ]] || return 1
	common=$(git_dir_of "$1" --git-common-dir) || return 1
	# The first entry of the list is the main worktree; a bare repository's has a "bare" line.
	while IFS= read -r line; do
		[[ -n "$line" ]] || break
		case "$line" in
		"worktree "*) main=${line#worktree } ;;
		bare) bare=true ;;
		esac
	done < <(rgit -C "$1" worktree list --porcelain 2>/dev/null)
	[[ -n "$main" && -d "$main" ]] || return 1
	main=$(cd "$main" && pwd -P) || return 1
	if [[ "$bare" == true ]]; then
		[[ "$main" == "$common" ]] || return 1
	else
		[[ "$(git_dir_of "$main" --git-common-dir)" == "$common" && "$(toplevel_of "$main")" == "$main" ]] || return 1
	fi
	printf '%s\n' "$main"
}

# True when <dir> has a .git of any kind: a file, a folder or a symlink, broken or not. A linked worktree whose admin
# folder is gone (its clone deleted, or on a volume that is not mounted) is still a checkout, though git, run there,
# sees no repository; so is one with an empty or broken .git folder.
has_dotgit() { # <dir>
	[[ -e "$1/.git" || -L "$1/.git" ]]
}

# Prints the nearest folder above the physical path <path> (the folder it is in, up to /) that has a .git of any kind
# (has_dotgit), and fails when none has. Git, run below a checkout whose .git it cannot read (a linked worktree whose
# clone is gone or not mounted, a broken symlink), does not see that checkout: it stops there, or looks past it. So
# toplevel_of says nothing of it, however deep: clone_problem and reviews_check (lib/worktree.sh) ask this as well.
dotgit_above() { # <path>
	local d=$1
	while [[ "$d" == /?* ]]; do
		d=${d%/*}
		if has_dotgit "${d:-/}"; then
			printf '%s\n' "${d:-/}"
			return 0
		fi
	done
	return 1
}

# Why a folder cannot serve as the review clone, or nothing. It must be a main clone's top folder (clone_root), and
# its <dir>.reviews folder must not land in a working tree: not in a clone the folder sits in, nor below a .git that
# git cannot read (dotgit_above). Shallow and partial clones fetch on demand from inside `git show`, which needs the
# credentials that the reviewer's sandbox removes. A new worktree takes a sparse clone's patterns, so it would lack
# files the review reads; the clone is left sparse.
clone_problem() { # <dir>
	local root outer
	if [[ ! -d "$1" ]] || ! root=$(clone_root "$1"); then
		echo "not a git repository"
	elif [[ "$root" != "$(cd "$1" && pwd -P)" ]]; then
		echo "not the top folder of a clone (that is $root)"
	elif outer=$(toplevel_of "$(dirname "$root")"); then
		echo "inside the working tree of $outer, where its .reviews folder would go"
	elif outer=$(dotgit_above "$root"); then
		echo "below $outer, which has a .git (a checkout's, even when git cannot read it), where its .reviews folder" \
			"would go"
	elif [[ "$(rgit -C "$1" rev-parse --is-shallow-repository)" == true ]]; then
		echo "shallow clone"
	elif is_partial_clone "$1"; then
		echo "partial clone"
	elif [[ "$(rgit -C "$1" config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
		echo "sparse checkout"
	fi
}

# The main clone for a --clone or config path: the path itself when it is one, else its clone_root, with a note.
# Unchanged when it is in no repository (clone_problem says so).
clone_path() { # <path> <what, for the note>
	local root
	if root=$(clone_root "$1") && [[ "$root" != "$(cd "$1" && pwd -P)" ]]; then
		echo "Note: $2 $1 is in the clone $root; using that" >&2
		printf '%s\n' "$root"
	else
		printf '%s\n' "$1"
	fi
}

# Older git sets extensions.partialClone, newer git a promisor remote with a filter.
is_partial_clone() { # <dir>
	local key value
	while read -r key value; do
		case "$key" in
		extensions.partialclone | remote.*.partialclonefilter) [[ -n "$value" ]] && return 0 ;;
		remote.*.promisor) [[ "$value" == true ]] && return 0 ;;
		esac
	done < <(rgit -C "$1" config --get-regexp '^(extensions\.partialclone|remote\..*\.(promisor|partialclonefilter))$' || true)
	return 1
}

# Remembers a scan's pick in <state_root>/clones.json.
remember_clone() { # <host/owner/repo> <dir>
	local file tmp
	file="$(state_root)/clones.json"
	mkdir -p "$(dirname "$file")"
	tmp=$(mktemp "$file.XXXXXX")
	if { jq -e 'objects' "$file" 2>/dev/null || echo '{}'; } |
		jq --arg k "$1" --arg v "$2" '.[$k] = $v' >"$tmp"; then
		mv "$tmp" "$file"
	else
		rm -f "$tmp"
	fi
}

# Prints the folders a lookup scans for clones, the config's `roots`, as a JSON array: missing, null or "" is the
# default, ["~/repos"]; a string is one folder; [] turns the scan off, and so does a value of another type.
clone_roots() {
	config_get '.roots | if . == null or . == "" then null elif type == "string" then [.] elif type == "array"
		then . else [] end' '["~/repos"]'
}

# Sets CLONE_DIR and CLONE_KIND (override, config, scan or cache) for a repo. The order: CLONE_OVERRIDE
# (--clone), the config `clones` map, clones.json, a scan of the config `roots`, then the cache clone. The repo's key,
# and the keys of the clones map, are compared as repo_key gives them. A cache clone is made from <url>, by default
# https://<host>/<owner>/<repo>.git: the run passes the host as host_key gives it, and the URL with the host as given.
# Notes go to stderr. Globals, not output, because the run needs both values.
# shellcheck disable=SC2034 # the globals are the result, read by the caller
find_clone() { # <host> <owner> <repo> [<url>]
	local key clones roots path problem root gitdir dir time cache name best="" best_time=-1
	if ! key=$(repo_key "$1/$2/$3"); then
		echo "Error: not a repository: $1/$2/$3" >&2
		return 1
	fi
	CLONE_DIR=""
	CLONE_KIND=""

	if [[ -n "${CLONE_OVERRIDE:-}" ]]; then
		path=$(clone_path "$(expand_home "$CLONE_OVERRIDE")" --clone)
		problem=$(clone_problem "$path")
		if [[ -n "$problem" ]]; then
			echo "Error: --clone $path: $problem" >&2
			return 1
		fi
		CLONE_DIR=$(cd "$path" && pwd)
		CLONE_KIND=override
		clone_matches "$CLONE_DIR" "$key" || echo "Note: no remote of $CLONE_DIR points at $key" >&2
		return 0
	fi

	# A value of the wrong type: no clones.
	clones=$(config_get '.clones | objects' '{}') || return 1
	roots=$(clone_roots) || return 1
	path=""
	while IFS= read -r name; do
		[[ "$(repo_key "$name" || true)" == "$key" ]] || continue
		path=$(jq -r --arg k "$name" '.[$k] | strings' <<<"$clones")
		[[ -z "$path" ]] || break
	done < <(jq -r 'keys_unsorted[]' <<<"${clones:-"{}"}")
	if [[ -n "$path" ]]; then
		path=$(clone_path "$(expand_home "$path")" "the configured clone")
		problem=$(clone_problem "$path")
		if [[ -z "$problem" ]]; then
			CLONE_DIR=$(cd "$path" && pwd)
			CLONE_KIND=config
			return 0
		fi
		echo "Note: skipping the configured clone $path: $problem" >&2
	fi

	path=$(jq -r --arg k "$key" '.[$k] // empty' "$(state_root)/clones.json" 2>/dev/null || true)
	if [[ -n "$path" && -z "$(clone_problem "$path")" ]] && clone_matches "$path" "$key"; then
		CLONE_DIR="$path"
		CLONE_KIND=scan
		return 0
	fi

	# A linked worktree's .git is a file, so -type d finds main clones only.
	while IFS= read -r root; do
		root=$(expand_home "$root")
		[[ -d "$root" ]] || continue
		while IFS= read -r gitdir; do
			dir=$(dirname "$gitdir")
			clone_matches "$dir" "$key" || continue
			problem=$(clone_problem "$dir")
			if [[ -n "$problem" ]]; then
				echo "Note: skipping $dir: $problem" >&2
				continue
			fi
			time=0
			[[ -f "$gitdir/FETCH_HEAD" ]] && time=$(date -r "$gitdir/FETCH_HEAD" +%s)
			if [[ "$time" -gt "$best_time" ]]; then
				best="$dir"
				best_time="$time"
			fi
		done < <(find "$root" -maxdepth 5 \( -name node_modules -o -name '*.reviews' \) -prune \
			-o -type d -name .git -print -prune 2>/dev/null | LC_ALL=C sort)
	done < <(jq -r '.[] | strings' <<<"${roots:-"[]"}")
	if [[ -n "$best" ]]; then
		CLONE_DIR=$(cd "$best" && pwd)
		CLONE_KIND=scan
		remember_clone "$key" "$CLONE_DIR"
		return 0
	fi

	# The cache folder and the clone in it are this user's only, as the review worktrees next to it (private_mkdir).
	cache="${XDG_CACHE_HOME:-$HOME/.cache}/gh-pr-review"
	path="$cache/clones/$key"
	private_mkdir "$cache" "$(dirname "$path")" || return 1
	if [[ ! -e "$path" && ! -L "$path" ]]; then
		cache_clone_make "$cache" "$key" "${4:-https://$1/$2/$3.git}" || return 1
	fi
	problem=$(cache_clone_problem "$path" "$key")
	if [[ -n "$problem" ]]; then
		echo "Error: $path is not a usable cache clone of $key: $problem." >&2
		printf 'It was left as it is. Move it away, then run again: mv -- %q %q\n' "$path" "$path.old" >&2
		return 1
	fi
	CLONE_DIR="$path"
	CLONE_KIND=cache
}

# Makes the cache clone of <host/owner/repo> at <cache>/clones/<host/owner/repo>, one run at a time: under the lock
# <cache>/locks/<host/owner/repo> (lock_take; a run that finds it held waits for it, up to an hour), it clones into a
# new folder beside its place, <repo>~clone.<random>, then moves the clone into place once complete: a rename in one
# folder, so a lookup never sees it half done, even when clones/ is another file system than locks/. A ~ is in no
# repo name, so that folder is never a cache clone, nor found by a scan (a bare clone has no .git folder). A clone
# that fails removes it; one left by a run killed while cloning is removed by the next run that makes the cache clone,
# under the lock. The lock folder holds its pid file only: one that holds other files is not taken, nor taken over when
# its run is gone, and they are left (lock_take). Fine when another run made the cache clone meanwhile.
cache_clone_make() { # <cache> <host/owner/repo> <url>
	local lock="$1/locks/$2" path="$1/clones/$2" stage
	private_mkdir "$1" "$(dirname "$lock")" || return 1
	private_mkdir "$1" "$(dirname "$path")" || return 1
	lock_take "$lock" "run making the cache clone of $2" 3600 || return 1
	if [[ ! -e "$path" && ! -L "$path" ]]; then
		echo "Note: no local clone of $2; making a cache clone: $path" >&2
		# Left by a run killed while cloning: no other run clones while this one holds the lock.
		rm -rf -- "$path~clone."*
		if ! stage=$(umask 077 && mktemp -d "$path~clone.XXXXXX"); then
			lock_release "$lock"
			echo "Error: could not make a folder for the cache clone beside $path" >&2
			return 1
		fi
		if ! (umask 077 && rgit_net clone --bare --quiet --end-of-options "$3" "$stage"); then
			rm -rf -- "$stage"
			lock_release "$lock"
			echo "Error: could not clone $3 (check gh auth and network)." >&2
			return 1
		fi
		if ! mv "$stage" "$path"; then
			rm -rf -- "$stage"
			lock_release "$lock"
			echo "Error: could not move the cache clone into place: $path" >&2
			return 1
		fi
	fi
	# The clone is in place: a lock that can't be removed is reported (lock_remove) and taken over by the next run.
	lock_release "$lock" || true
}

# Why <dir> cannot serve as the cache clone of <host/owner/repo>, or nothing. It must be what cache_clone_make makes:
# a bare repository at <dir> itself (not a folder inside another repository), with a remote for the repo and a HEAD
# commit (a clone that was stopped has none).
cache_clone_problem() { # <dir> <host/owner/repo>
	if [[ ! -d "$1" ]]; then
		echo "not a folder"
	elif [[ "$(git_dir_of "$1" --git-dir || true)" != "$(cd "$1" && pwd -P)" ]]; then
		echo "not a git repository"
	elif [[ "$(rgit -C "$1" rev-parse --is-bare-repository 2>/dev/null)" != true ]]; then
		echo "not a bare repository"
	elif ! clone_matches "$1" "$2"; then
		echo "no remote of it points at $2"
	elif ! rgit -C "$1" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null; then
		echo "it has no commits (a clone that was stopped)"
	fi
}
