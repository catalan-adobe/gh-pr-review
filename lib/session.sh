#!/usr/bin/env bash
# gh pr-review session: a program (the dashboard's agent, shell or editor) in a PR's review worktree, under the locks a
# review run takes. Functions only.
# Uses resolve_target (lib/common.sh), host_key (lib/clones.sh), pr_state_dir, pr_json_get, lock_take and lock_release
# (lib/state.sh), and pr_key, clone_lock and owned_worktree (lib/worktree.sh).

# What session_exit releases: the locks this session holds.
SESSION_PR_LOCK=""

# The `gh pr-review session <PR-URL> [--error-file <file>] -- <program> [<arg>...]` subcommand. Runs <program> in the
# PR's review worktree, the one its pr.json names, while it holds the PR's lock and the clone's lock for the PR, as a
# review run does: taken in the same order, without waiting, so a session is refused while a round or preview of the PR
# runs, and a round or preview started while the session runs is refused (lock_take: "another review of this PR is
# running"). The worktree is checked under the locks: a worktree of the clone (owned_worktree) in <clone>.reviews.
# The program runs as a child, not exec'd: the locks are released when it ends, however it ends (killed too), by this
# process's EXIT trap. Meanwhile the terminal's ctrl+c and ctrl+\ (SIGINT and SIGQUIT to the foreground group) end the
# program only: they are caught here with a handler that does nothing, and a caught signal is back to its default action
# in the program (an ignored one would stay ignored there). SIGTERM and SIGHUP end this process once the program has
# ended, its locks released.
# The worktree is the tool's: the next round or preview resets it (a forced checkout and a clean), so what the program
# changes there does not stay. Commit and push from your own clone.
# Exits with the program's status (128+N for a signal N), 126 or 127 when it can't be run, and 125, without running it,
# when the session can't start (no worktree, a lock held): the reason on stderr, or in <file> with --error-file (the
# dashboard shows it), which is emptied when the program starts.
cmd_session() { # <PR-URL> [--error-file <file>] -- <program> [<arg>...]
	local target="" usage errfile="" host key clone wt reviews real rc=0
	usage="Usage: gh pr-review session <PR-URL> [--error-file <file>] -- <program> [<arg>...]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--error-file)
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --error-file requires a file" >&2
				return 125
			}
			errfile=$2
			shift 2
			;;
		--)
			shift
			break
			;;
		-h | --help)
			echo "$usage"
			echo "Runs <program> in the PR's review worktree under the PR's locks: a round or preview of the PR is refused"
			echo "while it runs. The next round or preview resets the worktree: changes made there do not stay."
			return 0
			;;
		-*)
			echo "Unknown option for session: $1" >&2
			return 125
			;;
		*)
			[[ -z "$target" ]] || {
				echo "Extra argument: $1 (the program goes after --)" >&2
				return 125
			}
			target="$1"
			shift
			;;
		esac
	done
	if [[ ! "$target" =~ ^https?://[^/]+/[^/]+/[^/]+/pull/[0-9]+ || $# -eq 0 ]]; then
		echo "$usage" >&2
		return 125
	fi
	# Until the program starts, the errors go to the error file only.
	exec 4>&2
	if [[ -n "$errfile" ]] && ! exec 2>"$errfile"; then
		exec 4>&-
		echo "Error: could not write $errfile" >&2
		return 125
	fi
	# ctrl+c and ctrl+\ are the program's; SIGTERM and SIGHUP end the session through its EXIT trap.
	trap : INT QUIT
	trap 'exit 143' TERM
	trap 'exit 129' HUP
	trap session_exit EXIT
	resolve_target "$target"
	host=$(host_key "$GH_HOST_NAME") || {
		echo "Error: not a usable host: $GH_HOST_NAME" >&2
		return 125
	}
	# OWNER, REPO and PR_NUM are resolve_target's; PR_STATE_DIR is pr_json_get's and clone_lock's.
	# shellcheck disable=SC2153,SC2034
	key=$(pr_key "$host" "$OWNER" "$REPO" "$PR_NUM") && PR_STATE_DIR=$(pr_state_dir "$host" "$OWNER" "$REPO" "$PR_NUM") ||
		return 125
	if [[ ! -f "$PR_STATE_DIR/pr.json" ]]; then
		echo "Error: no review worktree of $OWNER/$REPO#$PR_NUM here: no round or preview of it ran on this machine" >&2
		return 125
	fi
	# The PR's lock, then the clone's, as a review run takes them; pr.json is read under the PR's lock.
	lock_take "$PR_STATE_DIR/lock" "review of this PR" || return 125
	SESSION_PR_LOCK="$PR_STATE_DIR/lock"
	clone=$(pr_json_get clone) && wt=$(pr_json_get worktree) || return 125
	if [[ -z "$clone" || -z "$wt" || ! -d "$clone" ]]; then
		echo "Error: no review worktree of $OWNER/$REPO#$PR_NUM here (its pr.json names none, or no clone)" >&2
		return 125
	fi
	clone_lock "$clone" "$key" || return 125
	reviews="$(cd -P "$clone" && pwd -P).reviews"
	if ! owned_worktree "$clone" "$wt" || ! real=$(cd -P "$wt" && pwd -P) || [[ "$real/" != "$reviews/"* ]]; then
		echo "Error: the review worktree of $OWNER/$REPO#$PR_NUM, $wt, is gone or no longer the tool's (gc removes" \
			"the worktree of a merged or closed PR): a round or preview makes it again" >&2
		return 125
	fi
	[[ -z "$errfile" ]] || : >"$errfile"
	exec 2>&4 4>&-
	# A child, in the worktree: exec runs a program only (no function or builtin of this script's).
	(cd "$real" && exec "$@") || rc=$?
	return "$rc"
}

# Releases the session's locks, the clone's first: on exit, however the session ends. Never changes its exit status.
session_exit() {
	[[ -z "${CLONE_LOCK:-}" ]] || lock_release "$CLONE_LOCK" || true
	[[ -z "$SESSION_PR_LOCK" ]] || lock_release "$SESSION_PR_LOCK" || true
}
