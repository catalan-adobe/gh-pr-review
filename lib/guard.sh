#!/usr/bin/env bash
# The reviewer's git sandbox: a read-only git on pi's PATH, no git credential helper or prompt, no hooks, and a
# tripwire on the review worktree around each pi call. A guard rail, not credential isolation: the reviewer keeps its gh
# access (the shepherd's drafting call has none: shepherd_pi_env in lib/shepherd.sh).
# Functions only.
# Uses rgit (lib/clones.sh).

# Puts lib/git-ro in <dir> as `git`, for pi_env.
pi_bin() { # <dir>
	mkdir -p "$1"
	cp "$(dirname "${BASH_SOURCE[0]}")/git-ro" "$1/git"
	chmod +x "$1/git"
}

# Sets PI_ARGS, the flags of every pi call the tool makes (the reviewer's passes and the shepherd's): print the reply,
# <model>, no context files, skills or extensions, high thinking, and <name> for its session. The reviewer's: its
# tools approved (it runs in the sandbox, pi_env), and GH_PR_REVIEW_PI_EXTENSION's extension when it is a file. With
# --no-tools (the shepherd's drafting, which reads only its prompt): no tool at all, built-in, extension or MCP
# (--no-tools --no-mcp), no project-local file (--no-approve) and no extension.
# shellcheck disable=SC2034 # the global is the result, read by the caller
pi_args() { # <model> <name> [--no-tools]
	if [[ "${3:-}" == --no-tools ]]; then
		PI_ARGS=(--print --model "$1" --no-context-files --no-skills --no-extensions --no-tools --no-mcp --no-approve
			--thinking high --name "$2")
		return 0
	fi
	PI_ARGS=(--print --model "$1" --no-context-files --no-skills --no-extensions --approve --thinking high --name "$2")
	if [[ -n "${GH_PR_REVIEW_PI_EXTENSION:-}" && -f "$GH_PR_REVIEW_PI_EXTENSION" ]]; then
		PI_ARGS+=(--extension "$GH_PR_REVIEW_PI_EXTENSION")
	fi
}

# 0 when git reads config from the environment (GIT_CONFIG_COUNT: git 2.31 and later). pi_env turns credentials and
# hooks off that way; an older git ignores it. The probe runs without GIT_CONFIG (`git config` would read that file
# only), without a parent git's -c settings (GIT_CONFIG_PARAMETERS, which win) and, as rgit (lib/clones.sh), without
# the GitHub tokens of the environment.
git_env_config() {
	[[ $(env -u GIT_CONFIG -u GIT_CONFIG_PARAMETERS -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN \
		-u GITHUB_ENTERPRISE_TOKEN GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gh-pr-review.probe GIT_CONFIG_VALUE_0=ok \
		git config --get gh-pr-review.probe 2>/dev/null) == ok ]]
}

# Runs a command (pi) in the sandbox: the wrapper in <bin-dir> first on PATH, the real git (the git on PATH now) in
# GH_PR_REVIEW_REAL_GIT, no credential helper, no hooks (core.fsmonitor included), no password prompt, no ssh, no
# optional locks and no index refresh in `git diff`: `git status` and `git diff` do not rewrite the index. Drops the
# settings a parent git passes on (`git -c ...` running an alias), which would win over these. Refuses (1) with a git
# that ignores GIT_CONFIG_COUNT.
pi_env() { # [--exec] <bin-dir> <command> [args...]
	local do_exec=false bin real
	if [[ "${1:-}" == --exec ]]; then
		do_exec=true
		shift
	fi
	bin=$1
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
	if [[ "$do_exec" == true ]]; then
		exec env -u GIT_CONFIG_PARAMETERS PATH="$bin:$PATH" GH_PR_REVIEW_REAL_GIT="$real" \
			GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= \
			GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null \
			GIT_CONFIG_KEY_2=diff.autoRefreshIndex GIT_CONFIG_VALUE_2=false \
			GIT_CONFIG_KEY_3=core.fsmonitor GIT_CONFIG_VALUE_3=false \
			GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false SSH_ASKPASS=false GIT_SSH_COMMAND=false \
			GIT_OPTIONAL_LOCKS=0 "$@"
	fi
	env -u GIT_CONFIG_PARAMETERS PATH="$bin:$PATH" GH_PR_REVIEW_REAL_GIT="$real" \
		GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= \
		GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null \
		GIT_CONFIG_KEY_2=diff.autoRefreshIndex GIT_CONFIG_VALUE_2=false \
		GIT_CONFIG_KEY_3=core.fsmonitor GIT_CONFIG_VALUE_3=false \
		GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false SSH_ASKPASS=false GIT_SSH_COMMAND=false \
		GIT_OPTIONAL_LOCKS=0 "$@"
}

# What the reviewer must not change. <clone> is the repository <worktree> belongs to: in local-clone mode, the user's
# clone, whose refs and stash the review worktree shares; with --fresh, the same folder as <worktree>.
# worktree.txt, what only the review can have changed: the review worktree's HEAD (commit and branch) and status, with
# every untracked file and every submodule whatever the config says (status.showUntrackedFiles, diff.ignoreSubmodules,
# submodule.<name>.ignore); the worktree's own refs (refs/worktree/, refs/bisect/, refs/rewritten/); and the PR's own
# refs, <own-refs>/* when given (nothing writes them while pi runs: the run before and after it, other PRs' runs in
# their own folders, and one run per PR at a time).
# stash.txt: the stash entries made in the review worktree as it is: on its HEAD, detached ("(no branch)" in the
# entry's commit, whatever the stash message). The stash is the clone's too: only such an entry, when new, can only
# have come from the review worktree. A stash of the user's own clone detached at the very same commit counts too.
# clone.txt: the clone's refs but refs/pr-review/, its HEAD and its stash, any of which the user may change while pi
# runs. Errors go in the files. 1 when the worktree's HEAD, status, refs or stash can't be read (a detached HEAD is
# fine): two such snapshots would compare equal, so the worktree can't be checked. 2 when <out-dir> or a file in it
# can't be written, even in part: no snapshot. Each step is checked: a caller's `|| ...` turns errexit off in here.
tripwire_snapshot() { # <clone> <worktree> <out-dir> [<own-refs>]
	local g=(--no-optional-locks -c core.hooksPath=/dev/null -c core.fsmonitor=false) ok=0 head branch status clone code=0
	local refs stash own=()
	[[ -z "${4:-}" ]] || own=("$4/")
	head=$(rgit -C "$2" "${g[@]}" rev-parse --verify HEAD 2>&1) || ok=1
	branch=$(rgit -C "$2" "${g[@]}" symbolic-ref -q HEAD 2>&1) || code=$?
	[[ $code -le 1 ]] || ok=1
	status=$(rgit -C "$2" "${g[@]}" status --porcelain --untracked-files=all --ignore-submodules=none 2>&1) || {
		status+="${status:+$'\n'}status failed: $?"
		ok=1
	}
	refs=$(rgit -C "$2" "${g[@]}" for-each-ref --format='ref %(objectname) %(refname)' refs/worktree/ refs/bisect/ \
		refs/rewritten/ ${own[@]+"${own[@]}"} 2>&1) || {
		refs+="${refs:+$'\n'}for-each-ref failed: $?"
		ok=1
	}
	# %P: the parents, the first one the HEAD the entry was made on; %s: the entry's commit's subject, which `git stash`
	# writes as "WIP on <branch>: …" or "On <branch>: …" (a message given to `stash store` is the reflog's, not this).
	stash=$(rgit -C "$2" "${g[@]}" -c log.showSignature=false stash list --no-color --format='%H %P%x09%s' 2>&1) || {
		status+="${status:+$'\n'}stash list failed: $?"
		ok=1
		stash=""
	}
	stash=$(printf '%s\n' "$stash" | awk -v h="$head" -F '\t' \
		'{ split($1, c, " ") } c[2] == h && ($2 ~ /^WIP on \(no branch\): / || $2 ~ /^On \(no branch\): /)')
	clone=$(
		{ rgit -C "$1" "${g[@]}" for-each-ref --format='%(objectname) %(refname)' 2>&1 ||
			echo "for-each-ref failed"; } |
			{ grep -v ' refs/pr-review/' || true; }
		echo "HEAD $(rgit -C "$1" "${g[@]}" rev-parse HEAD 2>&1) $(rgit -C "$1" "${g[@]}" symbolic-ref -q HEAD 2>&1)"
		rgit -C "$1" "${g[@]}" stash list 2>&1 || echo "stash list failed: $?"
	)
	if ! mkdir -p "$3" ||
		! printf 'HEAD %s\nbranch %s\n%s%s' "$head" "$branch" "${status:+$status$'\n'}" "${refs:+$refs$'\n'}" \
			>"$3/worktree.txt" ||
		! printf '%s' "${stash:+$stash$'\n'}" >"$3/stash.txt" || ! printf '%s\n' "$clone" >"$3/clone.txt"; then
		echo "Error: could not save the tripwire's snapshot in $3" >&2
		return 2
	fi
	return "$ok"
}

# 0 when nothing changed. 4 when the worktree changed, or the stash got an entry made in it: prints what did. A change
# in the clone only (a commit, a branch or a stash entry I make while pi runs) is no stop: 0, with a warning, also
# added to <warnings-file> when given.
tripwire_check() { # <before-dir> <after-dir> [warnings-file]
	local clone=same worktree=same stash=""
	cmp -s "$1/clone.txt" "$2/clone.txt" || clone=changed
	cmp -s "$1/worktree.txt" "$2/worktree.txt" || worktree=changed
	# New entries: the lines of the after-snapshot's stash.txt only (by FILENAME: the first file may be empty).
	if [[ -f "$2/stash.txt" ]]; then
		stash=$(awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !($0 in seen)' "$1/stash.txt" "$2/stash.txt" 2>&1) ||
			stash="could not compare the stash: $stash"
	fi
	if [[ $worktree == changed || -n "$stash" ]]; then
		if [[ $worktree == changed ]]; then
			echo "The reviewer changed the review worktree (its HEAD, its files or its refs):" >&2
			{ diff -u "$1/worktree.txt" "$2/worktree.txt" || true; } | tail -n +3 >&2
		fi
		if [[ -n "$stash" ]]; then
			echo "The reviewer stashed in the review worktree: the stash is the clone's too. New entries, made on its" \
				"HEAD:" >&2
			printf '%s\n' "$stash" | sed 's/^/    /' >&2
		fi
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
