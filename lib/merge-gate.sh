#!/usr/bin/env bash
# The merge gate: the first step of a review run. Before any loop check, clone or model call, it asks GitHub whether
# the PR can be merged as it is (merge_gate in lib/merge-gate.jq). A PR with conflicts, behind a base that requires
# an up-to-date branch, or that can't be rebased where rebase is the only merge method, is not reviewed: its author is
# told in a PR comment (a notice, once per head and reason), and the run exits with MERGE_GATE_EXIT. A closed or merged
# PR is not reviewed either, with no notice. Anything else, a state GitHub has not computed yet or a read that fails,
# is reviewed: the gate saves tokens, it never stands in the way of a review it can't judge.
#
# `--check` reads the gate too, and posts nothing: its JSON carries the notice and its revision, which the dashboard
# shows before `notice <PR> --revision <revision>` posts exactly that text.

MERGE_GATE_EXIT=8
# `notice --revision`: the notice is not the one shown (it changed, or there is none now). Nothing posted.
MERGE_NOTICE_CHANGED=7

# One read: the repository's merge methods and the PR's merge state. The preview header is for GitHub Enterprise
# Server versions that served mergeStateStatus and canBeRebased under it only; github.com ignores it.
# shellcheck disable=SC2016 # GraphQL variables, not shell
MERGE_GATE_QUERY='query($owner: String!, $repo: String!, $n: Int!) { repository(owner: $owner, name: $repo) {
  mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed
  pullRequest(number: $n) { state isDraft mergeable mergeStateStatus canBeRebased headRefOid headRefName
    baseRefName author { login } } } }'

# Prints the repository object of MERGE_GATE_QUERY for the PR, on one line. Fails when gh fails or the answer has no
# pull request (a GraphQL error).
merge_gate_read() { # <api-host> <owner> <repo> <N>
	gh api graphql --hostname "$1" -H 'Accept: application/vnd.github.merge-info-preview+json' \
		-f query="$MERGE_GATE_QUERY" -f owner="$2" -f repo="$3" -F n="$4" 2>/dev/null |
		jq -ce '.data.repository | select(.pullRequest | type == "object")' 2>/dev/null
}

# Prints {verdict, reason, state, mergeable, status, head, branch, base, author} on one line. GitHub computes whether a
# PR can be merged in the background, once a read asks: an unknown answer is read again, after 2, 3 and 5 seconds.
# Fails when no read succeeds. A verdict still unknown after the last read is printed as it is.
merge_gate_check() { # <api-host> <owner> <repo> <N>
	local data next verdict="" delay
	# A read that fails is tried again too; the last answer read is kept.
	for delay in 2 3 5 ""; do
		if data=$(merge_gate_read "$@") &&
			next=$(jq -ce -L "${LIB_DIR:?}" 'include "merge-gate"; merge_gate + (.pullRequest | {state, mergeable,
				status: .mergeStateStatus, head: .headRefOid, branch: .headRefName, base: .baseRefName,
				author: .author.login})' <<<"$data"); then
			verdict=$next
			[[ $(jq -r .verdict <<<"$verdict") == unknown ]] || break
		fi
		[[ -z "$delay" ]] || sleep "$delay"
	done
	[[ -n "$verdict" ]] || return 1
	printf '%s\n' "$verdict"
}

# The notice's text for <verdict> (merge_gate_check's), addressed to its author. Nothing for a verdict without one: a
# stop only has a notice (merge, unknown and closed have none, and no error either).
merge_notice_body() { # <verdict-json>
	jq -r -L "${LIB_DIR:?}" 'include "merge-gate"; select(.verdict == "stop" and (.reason | type == "string"))
		| "`\(.base)`" as $base | "`\(.branch)`" as $branch
		| {conflicts: "This PR has merge conflicts with \($base), so its review is on hold: GitHub can'"'"'t merge it as it is.\n\nTo continue: merge \($base) into \($branch) (or rebase it onto \($base)), resolve the conflicts and push.",
			behind: "\($branch) is behind \($base), and this repository requires branches to be up to date before merging, so its review is on hold.\n\nTo continue: update the branch (the **Update branch** button, or merge or rebase \($base)) and push.",
			rebase: "This PR can'"'"'t be rebased onto \($base) without conflicts, and rebase is the only merge method this repository allows, so its review is on hold.\n\nTo continue: rebase \($branch) onto \($base) locally, resolve the conflicts and force-push."}[.reason] as $what
		| select($what and (.author | type == "string" and length > 0))
		| merge_notice_marker(.head; .reason) + "\n"
			+ "@\(.author) " + $what + " Once the PR can be merged, ask for the review again.\n\n"
			+ "---\n*gh pr-review · merge check on `\(.head[0:7])`: no review was run.*"' <<<"$1"
}

# Whether <me> already posted the notice for this head and reason (merge_notice_posted in lib/merge-gate.jq): prints
# yes, no or unknown. Every page of the PR's comments must be read for a no: a read that fails, whole or part way
# through the pages, or that gives no page or a page that is not a list of comments (empty, null, an object), is tried
# once more, then unknown.
merge_notice_lookup() { # <api-host> <owner> <repo> <N> <me> <head> <reason>
	local json try rc
	for try in 1 2; do
		if json=$(gh api --hostname "$1" --paginate "repos/$2/$3/issues/$4/comments?per_page=100" 2>/dev/null); then
			rc=0
			jq -se -L "${LIB_DIR:?}" --arg me "$5" --arg head "$6" --arg reason "$7" \
				'include "merge-gate"; if length > 0 and all(.[]; type == "array") then add | merge_notice_posted($me; $head; $reason)
					else error("not a list of comments") end' <<<"$json" >/dev/null 2>&1 ||
				rc=$?
			case "$rc" in
			0) echo yes && return 0 ;;
			1) echo no && return 0 ;;
			esac
		fi
		[[ "$try" == 2 ]] || sleep 1
	done
	echo unknown
}

# The revision of a notice's text: what `notice --revision` posts only while it is the same.
merge_notice_revision() { # <body>
	printf '%s' "$1" | dash_sha256 -
}

# Reads the gate for the PR resolve_target set, as <me> (the account that would post the notice), and prints
# {verdict, reason, status, mergeable, head, base, branch, author, notice, revision, told} on one line: notice, its
# revision and told (yes, no or unknown: merge_notice_lookup) only for a verdict with a notice and a PR that is not
# <me>'s, null otherwise. Fails when GitHub can't be read.
merge_gate_assess() { # <me>
	local verdict body="" revision="" told=""
	verdict=$(merge_gate_check "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") || return 1
	if [[ $(jq -r .verdict <<<"$verdict") == stop && $(jq -r '.author // ""' <<<"$verdict") != "$1" ]] &&
		body=$(merge_notice_body "$verdict") && [[ -n "$body" ]]; then
		revision=$(merge_notice_revision "$body") || revision=""
		told=$(merge_notice_lookup "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" "$1" "$(jq -r .head <<<"$verdict")" \
			"$(jq -r .reason <<<"$verdict")")
	else
		body=""
	fi
	jq -c --arg body "$body" --arg revision "$revision" --arg told "$told" \
		'. + {notice: (if $body == "" then null else $body end), revision: (if $revision == "" then null else $revision end),
			told: (if $told == "" then null else $told end)}' <<<"$verdict"
}

# One line on what the gate decided to stop on.
merge_gate_why() { # <merge-json>
	jq -r '{conflicts: "it has merge conflicts with `\(.base)`",
		behind: "`\(.branch)` is behind `\(.base)`, which requires an up-to-date branch",
		rebase: "it can'"'"'t be rebased onto `\(.base)`, the only merge method the repository allows",
		merged: "it is merged", closed: "it is closed"}[.reason // ""] // "it can'"'"'t be merged"' <<<"$1"
}

# The gate's line for a run, from merge_gate_assess's JSON.
merge_gate_line() { # <merge-json>
	case "$(jq -r .verdict <<<"$1")" in
	merge) echo "    merge check: proceeding with the review ($(jq -r '.status | ascii_downcase' <<<"$1"))" ;;
	unknown) echo "    merge check: GitHub has not said whether the PR can be merged ($(jq -r '"\(.mergeable // "?") · \(.status // "?")" | ascii_downcase' <<<"$1")); reviewing it anyway." ;;
	*) echo "    merge check: the PR can't be merged as it is: $(merge_gate_why "$1")." ;;
	esac
}

# Posts <body> as a comment on the PR and prints its URL.
merge_notice_post() { # <api-host> <owner> <repo> <N> <body>
	jq -nc --arg b "$5" '{body: $b}' |
		gh api --hostname "$1" --method POST "repos/$2/$3/issues/$4/comments" --input - |
		jq -r '.html_url // empty'
}

# Posts the notice of <merge-json> as <me>, under the PR's lock (PR_STATE_DIR's, the review's). There, right before
# the post, it reads the merge state again: a confirmation can wait long, and the PR may have been fixed, closed or
# changed meanwhile; only a notice whose text is still the one confirmed is posted. Then it reads the PR's comments
# again: two runs never both post it. Prints what it did. 0 when the notice is on the PR (posted, or found there),
# MERGE_NOTICE_CHANGED when it no longer applies as confirmed, 1 when it is not posted otherwise.
merge_notice_send() { # <merge-json> <me>
	local told url rc=1 now body
	if ! pr_lock; then
		echo "    Notice not posted: another run of this PR holds its lock." >&2
		return 1
	fi
	if ! now=$(merge_gate_check "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM"); then
		told=unreadable
	elif ! body=$(merge_notice_body "$now") || [[ "$body" != "$(jq -r .notice <<<"$1")" ]]; then
		told=changed
	else
		told=$(merge_notice_lookup "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" "$2" "$(jq -r .head <<<"$1")" \
			"$(jq -r .reason <<<"$1")")
	fi
	case "$told" in
	unreadable)
		echo "Warning: could not read the PR's merge state again before posting: no notice posted." >&2
		;;
	changed)
		case "$(jq -r .verdict <<<"$now")" in
		merge) body="it can be merged now" ;;
		unknown) body="GitHub has not said whether it can be merged" ;;
		*) body=$(merge_gate_why "$now") ;;
		esac
		echo "    Notice not posted: the PR changed since it was confirmed: ${body}." >&2
		rc=$MERGE_NOTICE_CHANGED
		;;
	yes)
		echo "    The author was already told, for this commit ($(jq -r '.head[0:7]' <<<"$1")): no new notice."
		rc=0
		;;
	unknown)
		echo "Warning: could not read the PR's comments, so a notice already there could not be ruled out: none posted." >&2
		;;
	*)
		if url=$(merge_notice_post "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" "$(jq -r .notice <<<"$1")") && [[ -n "$url" ]]; then
			echo "✓  Notice posted → ${url}"
			rc=0
		else
			echo "Warning: could not post the notice on the PR." >&2
		fi
		;;
	esac
	pr_unlock
	trap - EXIT
	return "$rc"
}

# Prints the notice of <merge-json> as it reads on the PR, between rules (its marker line left out).
merge_notice_show() { # <merge-json>
	echo ""
	echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	jq -r .notice <<<"$1" | sed 1d
	echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	echo ""
}

# Whether to post: -y (<yes> true) says yes; else the terminal is asked, Enter for yes; no terminal is a no.
merge_notice_confirm() { # <yes>
	local answer
	[[ "$1" != true ]] || return 0
	if [[ ! -t 0 ]]; then
		echo "    Not posted: no terminal to ask on (-y posts it)."
		return 1
	fi
	read -r -p "Post this notice on the PR? [Y/n] " answer || answer=n
	[[ -z "$answer" || "$answer" == [Yy]* ]]
}

# The gate of a review run, for the PR resolve_target set: returns 0 to review it, MERGE_GATE_EXIT not to. Sets
# MERGE_GATE, merge_gate_assess's JSON ("" when GitHub could not be read). Reads ME (the account posting), POST_TO_PR
# (--no-post posts no notice), MERGE_NOTICE_OFF (--no-merge-notice: none either) and YES (-y posts it without asking;
# without a terminal and without -y it is not posted). On your own PR, no notice: you are the one to tell.
merge_gate_run() {
	MERGE_GATE=""
	if ! MERGE_GATE=$(merge_gate_assess "$ME"); then
		MERGE_GATE=""
		echo "Warning: could not read whether GitHub can merge the PR; reviewing it anyway." >&2
		return 0
	fi
	merge_gate_line "$MERGE_GATE"
	case "$(jq -r .verdict <<<"$MERGE_GATE")" in
	merge | unknown) return 0 ;;
	closed)
		echo "Not reviewed (exit ${MERGE_GATE_EXIT}): $(merge_gate_why "$MERGE_GATE"). --skip-merge-check reviews it anyway." >&2
		return "$MERGE_GATE_EXIT"
		;;
	esac
	if [[ $(jq -r '.notice // ""' <<<"$MERGE_GATE") == "" ]]; then
		if [[ $(jq -r '.author // ""' <<<"$MERGE_GATE") == "$ME" ]]; then
			echo "    No notice posted: this is your own PR."
		else
			echo "Warning: could not write the notice for the PR's author." >&2
		fi
	elif [[ "$POST_TO_PR" != true ]]; then
		echo "    No notice posted (--no-post)."
	elif [[ "${MERGE_NOTICE_OFF:-false}" == true ]]; then
		echo "    No notice posted (--no-merge-notice)."
	elif [[ $(jq -r .told <<<"$MERGE_GATE") == yes ]]; then
		echo "    The author was already told, for this commit ($(jq -r '.head[0:7]' <<<"$MERGE_GATE")): no new notice."
	elif [[ $(jq -r .told <<<"$MERGE_GATE") == unknown ]]; then
		echo "Warning: could not read the PR's comments, so a notice already there could not be ruled out: none posted." >&2
	else
		merge_notice_show "$MERGE_GATE"
		if merge_notice_confirm "$YES"; then
			merge_notice_send "$MERGE_GATE" "$ME" || true
		fi
	fi
	echo "Not reviewed (exit ${MERGE_GATE_EXIT}): the PR can't be merged as it is. --skip-merge-check reviews it anyway." >&2
	return "$MERGE_GATE_EXIT"
}

# `gh pr-review notice <PR> [-u <login>] [-y] [--revision <revision>]`: the merge gate's notice alone. When GitHub can't
# merge the PR as it is, shows the notice and posts it, after a confirmation (-y: without one). With --revision (and
# -y and -u, as the dashboard runs it), only while the notice is that text: one shown and confirmed. Exits 0 when the
# notice is on the PR (posted, or there already), 7 when --revision's text is not the notice now (nothing posted), 1
# otherwise: nothing to post, or not posted.
cmd_notice() {
	local usage='Usage: gh pr-review notice <PR-URL | PR-number> [-u <login>] [-y] [--revision <revision>]'
	local target="" login="${GH_PR_REVIEW_USER:-}" yes=false revision="" merge
	while [[ $# -gt 0 ]]; do
		case "$1" in
		-h | --help)
			echo "$usage"
			return 0
			;;
		-y | --yes)
			yes=true
			shift
			;;
		-u | --user)
			login=${2:-}
			shift 2 || {
				echo "$usage" >&2
				return 1
			}
			;;
		--revision)
			# An empty one is refused: a revision asked for is never ignored.
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --revision requires the revision shown" >&2
				echo "$usage" >&2
				return 1
			}
			revision=$2
			shift 2
			;;
		-*)
			echo "$usage" >&2
			return 1
			;;
		*)
			[[ -z "$target" ]] || {
				echo "$usage" >&2
				return 1
			}
			target=$1
			shift
			;;
		esac
	done
	if [[ -z "$target" ]] || { [[ -n "$revision" ]] && [[ "$yes" != true || ! "$revision" =~ ^[a-f0-9]{64}$ || -z "$login" ]]; }; then
		echo "$usage" >&2
		return 1
	fi
	use_gh_user "$login" "$(url_api_host "$target")"
	resolve_target "$target"
	local host
	# PR_STATE_DIR: the lock merge_notice_send takes (pr_lock).
	# shellcheck disable=SC2034
	host=$(host_key "$GH_HOST_NAME") && PR_STATE_DIR=$(pr_state_dir "$host" "$OWNER" "$REPO" "$PR_NUM") || return 1
	ME=$(operator_login "$GH_API_HOST") || return 1
	if [[ -n "$login" && "$ME" != "$login" ]]; then
		echo "Error: GitHub is using a different account than $login; nothing was posted." >&2
		return 1
	fi
	if ! merge=$(merge_gate_assess "$ME"); then
		echo "Error: could not read whether GitHub can merge the PR; nothing was posted." >&2
		return 1
	fi
	echo "🔍  PR #${PR_NUM} — ${OWNER}/${REPO}"
	merge_gate_line "$merge"
	if [[ -n "$revision" && $(jq -r '.revision // ""' <<<"$merge") != "$revision" ]]; then
		echo "Error: the notice is not the one shown (the PR changed since): nothing was posted." >&2
		return "$MERGE_NOTICE_CHANGED"
	fi
	if [[ $(jq -r '.notice // ""' <<<"$merge") == "" ]]; then
		if [[ $(jq -r .verdict <<<"$merge") == stop && $(jq -r '.author // ""' <<<"$merge") == "$ME" ]]; then
			echo "Nothing to post: this is your own PR." >&2
		else
			echo "Nothing to post: there is no notice for this PR." >&2
		fi
		return 1
	fi
	if [[ $(jq -r .told <<<"$merge") == yes ]]; then
		echo "    The author was already told, for this commit ($(jq -r '.head[0:7]' <<<"$merge")): no new notice."
		return 0
	fi
	merge_notice_show "$merge"
	merge_notice_confirm "$yes" || return 1
	merge_notice_send "$merge" "$ME"
}
