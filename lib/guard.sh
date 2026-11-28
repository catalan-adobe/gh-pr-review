#!/usr/bin/env bash
# The reviewer's git sandbox: a read-only git on pi's PATH, no git credential helper or prompt, no hooks, and a
# tripwire on the review worktree around each pi call. A guard rail, not credential isolation: pi keeps its gh access.
# Functions only.

# Puts lib/git-ro in <dir> as `git`, for pi_env.
pi_bin() { # <dir>
	mkdir -p "$1"
	cp "$(dirname "${BASH_SOURCE[0]}")/git-ro" "$1/git"
	chmod +x "$1/git"
}

# 0 when git reads config from the environment (GIT_CONFIG_COUNT: git 2.31 and later). pi_env turns credentials and
# hooks off that way; an older git ignores it. The probe runs without GIT_CONFIG (`git config` would read that file
# only) and without a parent git's -c settings (GIT_CONFIG_PARAMETERS, which win).
git_env_config() {
	[[ $(env -u GIT_CONFIG -u GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gh-pr-review.probe \
		GIT_CONFIG_VALUE_0=ok git config --get gh-pr-review.probe 2>/dev/null) == ok ]]
}

# Runs a command (pi) in the sandbox: the wrapper in <bin-dir> first on PATH, the real git (the git on PATH now) in
# GH_PR_REVIEW_REAL_GIT, no credential helper, no hooks (core.fsmonitor included), no password prompt, no ssh, no
# optional locks and no index refresh in `git diff`: `git status` and `git diff` do not rewrite the index. Drops the
# settings a parent git passes on (`git -c ...` running an alias), which would win over these. Refuses (1) with a git
# that ignores GIT_CONFIG_COUNT.
pi_env() { # <bin-dir> <command> [args...]
	local bin=$1 real
	shift
	real=$(command -v git) || {
		echo "Error: git not found" >&2
		return 1
	}
	git_env_config || {
		echo "Error: this git ignores GIT_CONFIG_COUNT, so the reviewer's git can't be made read-only:" \
			"install git 2.31 or later" >&2
		return 1
	}
	env -u GIT_CONFIG_PARAMETERS PATH="$bin:$PATH" GH_PR_REVIEW_REAL_GIT="$real" \
		GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= \
		GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null \
		GIT_CONFIG_KEY_2=diff.autoRefreshIndex GIT_CONFIG_VALUE_2=false \
		GIT_CONFIG_KEY_3=core.fsmonitor GIT_CONFIG_VALUE_3=false \
		GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false SSH_ASKPASS=false GIT_SSH_COMMAND=false \
		GIT_OPTIONAL_LOCKS=0 "$@"
}

# What the reviewer must not change. worktree.txt: the review worktree's HEAD (commit and branch) and status, with
# every untracked file and every submodule whatever the config says (status.showUntrackedFiles, diff.ignoreSubmodules,
# submodule.<name>.ignore). clone.txt: the clone's refs but refs/pr-review/, its HEAD and its stash. Errors go in the
# files. 1 when the worktree's HEAD or status can't be read (a detached HEAD is fine): two such snapshots would compare
# equal, so the worktree can't be checked. 2 when <out-dir> or a file in it can't be written, even in part: no
# snapshot. Each step is checked: a caller's `|| ...` turns errexit off in here.
tripwire_snapshot() { # <clone> <worktree> <out-dir>
	local g=(--no-optional-locks -c core.hooksPath=/dev/null -c core.fsmonitor=false) ok=0 head branch status clone code=0
	head=$(git -C "$2" "${g[@]}" rev-parse --verify HEAD 2>&1) || ok=1
	branch=$(git -C "$2" "${g[@]}" symbolic-ref -q HEAD 2>&1) || code=$?
	[[ $code -le 1 ]] || ok=1
	status=$(git -C "$2" "${g[@]}" status --porcelain --untracked-files=all --ignore-submodules=none 2>&1) || {
		status+="${status:+$'\n'}status failed: $?"
		ok=1
	}
	clone=$(
		{ git -C "$1" "${g[@]}" for-each-ref --format='%(objectname) %(refname)' 2>&1 || echo "for-each-ref failed"; } |
			{ grep -v ' refs/pr-review/' || true; }
		echo "HEAD $(git -C "$1" "${g[@]}" rev-parse HEAD 2>&1) $(git -C "$1" "${g[@]}" symbolic-ref -q HEAD 2>&1)"
		git -C "$1" "${g[@]}" stash list 2>&1 || echo "stash list failed: $?"
	)
	if ! mkdir -p "$3" || ! printf 'HEAD %s\nbranch %s\n%s' "$head" "$branch" "${status:+$status$'\n'}" >"$3/worktree.txt" ||
		! printf '%s\n' "$clone" >"$3/clone.txt"; then
		echo "Error: could not save the tripwire's snapshot in $3" >&2
		return 2
	fi
	return "$ok"
}

# 0 when nothing changed. 4 when the worktree changed: prints what did. A change in the clone only (a commit or a
# branch I make while pi runs) is no stop: 0, with a warning, also added to <warnings-file> when given.
tripwire_check() { # <before-dir> <after-dir> [warnings-file]
	local clone=same
	cmp -s "$1/clone.txt" "$2/clone.txt" || clone=changed
	if ! cmp -s "$1/worktree.txt" "$2/worktree.txt"; then
		echo "The reviewer changed the review worktree (its HEAD or its files):" >&2
		{ diff -u "$1/worktree.txt" "$2/worktree.txt" || true; } | tail -n +3 >&2
		if [[ $clone == changed ]]; then
			echo "and the clone's refs, HEAD or stash:" >&2
			{ diff -u "$1/clone.txt" "$2/clone.txt" || true; } | tail -n +3 >&2
		fi
		return 4
	fi
	if [[ $clone == changed ]]; then
		{
			echo "Warning: the clone's refs, HEAD or stash changed while the reviewer ran (the review worktree did not):"
			{ diff -u "$1/clone.txt" "$2/clone.txt" || true; } | tail -n +3
		} >"$2/warning.txt"
		cat "$2/warning.txt" >&2
		[[ -z "${3:-}" ]] || cat "$2/warning.txt" >>"$3"
	fi
	return 0
}
