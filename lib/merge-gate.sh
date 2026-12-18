#!/usr/bin/env bash
# The merge gate: the first step of a review run. Before any loop check, clone or model call, it asks GitHub whether
# the PR can be merged as it is (merge_gate in lib/merge-gate.jq). A PR with conflicts, behind a base that requires
# an up-to-date branch, or that can't be rebased where rebase is the only merge method, is not reviewed: its author is
# told in a PR comment (a notice, once per head and reason), and the run exits with MERGE_GATE_EXIT. A closed or merged
# PR is not reviewed either, with no notice. Anything else, a state GitHub has not computed yet or a read that fails,
# is reviewed: the gate saves tokens, it never stands in the way of a review it can't judge.

MERGE_GATE_EXIT=8

# One read: the repository's merge methods and the PR's merge state. The preview header is for GitHub Enterprise
# Server versions that served mergeStateStatus and canBeRebased under it only; github.com ignores it.
# shellcheck disable=SC2016 # GraphQL variables, not shell
MERGE_GATE_QUERY='query($owner: String!, $repo: String!, $n: Int!) { repository(owner: $owner, name: $repo) {
  mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed
  pullRequest(number: $n) { state isDraft mergeable mergeStateStatus canBeRebased headRefOid headRefName
    baseRefName } } }'

# Prints the repository object of MERGE_GATE_QUERY for the PR, on one line. Fails when gh fails or the answer has no
# pull request (a GraphQL error).
merge_gate_read() { # <api-host> <owner> <repo> <N>
	gh api graphql --hostname "$1" -H 'Accept: application/vnd.github.merge-info-preview+json' \
		-f query="$MERGE_GATE_QUERY" -f owner="$2" -f repo="$3" -F n="$4" 2>/dev/null |
		jq -ce '.data.repository | select(.pullRequest | type == "object")' 2>/dev/null
}

# Prints {verdict, reason, state, mergeable, status, head, branch, base} on one line. GitHub computes whether a PR
# can be merged in the background, once a read asks: an unknown answer is read again, after 2, 3 and 5 seconds. Fails
# when no read succeeds. A verdict still unknown after the last read is printed as it is.
merge_gate_check() { # <api-host> <owner> <repo> <N>
	local data next verdict="" delay
	# A read that fails is tried again too; the last answer read is kept.
	for delay in 2 3 5 ""; do
		if data=$(merge_gate_read "$@") &&
			next=$(jq -ce -L "${LIB_DIR:?}" 'include "merge-gate"; merge_gate + (.pullRequest | {state, mergeable,
				status: .mergeStateStatus, head: .headRefOid, branch: .headRefName, base: .baseRefName})' <<<"$data"); then
			verdict=$next
			[[ $(jq -r .verdict <<<"$verdict") == unknown ]] || break
		fi
		[[ -z "$delay" ]] || sleep "$delay"
	done
	[[ -n "$verdict" ]] || return 1
	printf '%s\n' "$verdict"
}

# The notice's text for <verdict> (merge_gate_check's), addressed to <author>.
merge_notice_body() { # <verdict-json> <author>
	jq -r -L "${LIB_DIR:?}" --arg author "$2" 'include "merge-gate";
		"`\(.base)`" as $base | "`\(.branch)`" as $branch
		| {conflicts: "This PR has merge conflicts with \($base), so its review is on hold: GitHub can'"'"'t merge it as it is.\n\nTo continue: merge \($base) into \($branch) (or rebase it onto \($base)), resolve the conflicts and push.",
			behind: "\($branch) is behind \($base), and this repository requires branches to be up to date before merging, so its review is on hold.\n\nTo continue: update the branch (the **Update branch** button, or merge or rebase \($base)) and push.",
			rebase: "This PR can'"'"'t be rebased onto \($base) without conflicts, and rebase is the only merge method this repository allows, so its review is on hold.\n\nTo continue: rebase \($branch) onto \($base) locally, resolve the conflicts and force-push."}[.reason] as $what
		| select($what)
		| merge_notice_marker(.head; .reason) + "\n"
			+ "@\($author) " + $what + " The review runs once the PR can be merged.\n\n"
			+ "---\n*gh pr-review · merge check on `\(.head[0:7])`: no review was run.*"' <<<"$1"
}

# 0 when <me> already posted the notice for this head and reason (merge_notice_posted in lib/merge-gate.jq). A read
# that fails is no: the notice is posted, the author being told matters more than a repeat.
merge_notice_known() { # <api-host> <owner> <repo> <N> <me> <head> <reason>
	gh api --hostname "$1" --paginate "repos/$2/$3/issues/$4/comments?per_page=100" 2>/dev/null |
		jq -se -L "${LIB_DIR:?}" --arg me "$5" --arg head "$6" --arg reason "$7" \
			'include "merge-gate"; add // [] | merge_notice_posted($me; $head; $reason)' >/dev/null 2>&1
}

# Posts <body> as a comment on the PR and prints its URL.
merge_notice_post() { # <api-host> <owner> <repo> <N> <body>
	jq -nc --arg b "$5" '{body: $b}' |
		gh api --hostname "$1" --method POST "repos/$2/$3/issues/$4/comments" --input - |
		jq -r '.html_url // empty'
}

# One line on what the gate decided to stop on.
merge_gate_why() { # <verdict-json>
	jq -r '{conflicts: "it has merge conflicts with `\(.base)`",
		behind: "`\(.branch)` is behind `\(.base)`, which requires an up-to-date branch",
		rebase: "it can'"'"'t be rebased onto `\(.base)`, the only merge method the repository allows",
		merged: "it is merged", closed: "it is closed"}[.reason] // "it can'"'"'t be merged"' <<<"$1"
}

# The gate, for the PR resolve_target set: returns 0 to review it, MERGE_GATE_EXIT not to. Reads PR_AUTHOR, ME (the
# account posting, "" when unknown), POST_TO_PR (--no-post posts no notice) and YES (-y posts it without asking; without
# a terminal and without -y it is not posted). On your own PR, no notice: you are the one to tell.
merge_gate_run() {
	local verdict kind reason head body answer url
	if ! verdict=$(merge_gate_check "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM"); then
		echo "Warning: could not read whether GitHub can merge the PR; reviewing it anyway." >&2
		return 0
	fi
	kind=$(jq -r .verdict <<<"$verdict")
	reason=$(jq -r '.reason // ""' <<<"$verdict")
	head=$(jq -r '.head // ""' <<<"$verdict")
	case "$kind" in
	merge)
		echo "    merge check: can be merged ($(jq -r '.status | ascii_downcase' <<<"$verdict"))"
		return 0
		;;
	unknown)
		echo "    merge check: GitHub has not said whether the PR can be merged ($(jq -r '"\(.mergeable // "?") · \(.status // "?")" | ascii_downcase' <<<"$verdict")); reviewing it anyway."
		return 0
		;;
	closed)
		echo "Not reviewed (exit ${MERGE_GATE_EXIT}): $(merge_gate_why "$verdict"). --skip-merge-check reviews it anyway." >&2
		return "$MERGE_GATE_EXIT"
		;;
	esac

	echo "    merge check: the PR can't be merged as it is: $(merge_gate_why "$verdict")."
	body=$(merge_notice_body "$verdict" "$PR_AUTHOR") || body=""
	if [[ -z "$body" ]]; then
		echo "Warning: could not write the notice for the PR's author." >&2
	elif [[ "$POST_TO_PR" != true ]]; then
		echo "    No notice posted (--no-post)."
	elif [[ -n "${ME:-}" && "$ME" == "$PR_AUTHOR" ]]; then
		echo "    No notice posted: this is your own PR."
	elif [[ -n "${ME:-}" ]] && merge_notice_known "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" "$ME" "$head" "$reason"; then
		echo "    The author was already told, for this commit (${head:0:7}): no new notice."
	else
		echo ""
		echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
		printf '%s\n' "$body" | sed 1d
		echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
		echo ""
		answer=y
		if [[ "$YES" != true ]]; then
			answer=n
			if [[ -t 0 ]]; then
				read -r -p "Post this notice on the PR? [Y/n] " answer || answer=n
				[[ -n "$answer" ]] || answer=y
			else
				echo "    Not posted: no terminal to ask on (-y posts it)."
			fi
		fi
		if [[ "$answer" == [Yy]* ]]; then
			if url=$(merge_notice_post "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" "$body") && [[ -n "$url" ]]; then
				echo "✓  Notice posted → ${url}"
			else
				echo "Warning: could not post the notice on the PR." >&2
			fi
		fi
	fi
	echo "Not reviewed (exit ${MERGE_GATE_EXIT}): the PR can't be merged as it is. --skip-merge-check reviews it anyway." >&2
	return "$MERGE_GATE_EXIT"
}
