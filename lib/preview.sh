#!/usr/bin/env bash
# A dashboard preview is a local, reviewed snapshot. Its body, decision, account and baseline travel together.

preview_id_valid() {
	[[ "$1" =~ ^[0-9]{1,20}-[0-9]{1,20}-[0-9]{1,20}$ ]]
}

# Run folder for a validated dashboard job ID, before it is renamed to preview-job-<id>.
preview_run_dir_new() {
	local name="job-$1"
	if [[ -e "$PR_STATE_DIR/preview-$name" || -e "$PR_STATE_DIR/run-$name" ]]; then
		echo "Error: a review run already has that preview ID." >&2
		return 1
	fi
	pr_state_mkdir && mkdir -m 700 "$PR_STATE_DIR/run-$name" && echo "$PR_STATE_DIR/run-$name"
}

# Called after the model is done, under the PR lock. No GitHub mutations, even when automatic follow-ups are on.
save_review_preview() {
	local promoted tmp
	[[ -n "$REVIEW" && -n "$RECORD_FILE" && -n "$ME" ]] || return 1
	decide_review >&2
	if [[ "$DECISION" != comment && "$ME" == "$PR_AUTHOR" ]]; then
		echo "Note: GitHub blocks ${DECISION} on your own PR; saving the preview as a comment."
		DECISION=comment
	elif [[ "$DECISION" == approve ]] && ! no_open_critical "$RECORD_FILE"; then
		DECISION=comment
	fi
	echo "Saved review type: $DECISION"
	promoted=$(printf '%s' "$REVIEW" | jq -c -Rs -L "$LIB_DIR" --slurpfile r "$RECORD_FILE" 'include "records";
		. as $body | $r[0] | {promoted: promoted_shown($body)}' | review_promoted_items) || return 1
	review_promoted_note "$promoted"
	tmp=$(mktemp "$SESSION_DIR/.preview.XXXXXX") || return 1
	if ! (
		umask 077
		printf '%s' "$REVIEW" | jq -Rs --arg key "$PR_KEY" --arg account "$ME" \
			--arg decision "$DECISION" --arg head "$HEAD_SHA" --arg base "$BASE_BRANCH" \
			--arg clone "$([[ "$FRESH" == true ]] || printf '%s' "$CLONE_DIR")" --argjson ids "$ROUND_IDS" \
			--slurpfile r "$RECORD_FILE" '{schema: 1, key: $key, account: $account, decision: $decision, head: $head,
			base_ref: $base, clone: $clone, round_ids: $ids, record: $r[0], body: .}' >"$tmp"
	) ||
		! mv -f "$tmp" "$SESSION_DIR/preview.json"; then
		rm -f "$tmp"
		return 1
	fi
}

# Read the snapshot once. The revision covers everything used to publish it, not just the text shown in the dialog.
read_review_preview() { # <run directory> <canonical PR key>
	if [[ -e "$1/post.json" || -e "$1/posted.md" ]]; then
		echo "Error: posting was already attempted for this preview; check the PR before starting another review." >&2
		return 1
	fi
	if ! [[ -f "$1/preview.json" && ! -L "$1/preview.json" ]] ||
		! jq -ces --arg key "$2" 'select(length == 1) | .[0] | select(.schema == 1 and .key == $key and
			(.account | type == "string" and length > 0) and (.decision | IN("comment", "approve", "request-changes")) and
			(.head | type == "string" and test("^[a-f0-9]{40}$|^[a-f0-9]{64}$")) and (.base_ref | type == "string") and
			(.body | type == "string" and length > 0 and (contains("\u0000") | not)) and
			(.round_ids | type == "array") and (.record | .preview == true and (.counts | type == "object") and
			(.round | type == "number" and . >= 1 and . == floor)))' "$1/preview.json" 2>/dev/null; then
		echo "Error: no saved preview here (it may have been posted, removed or created with an older CLI)." >&2
		return 1
	fi
}

cmd_preview() { # <PR-URL> <id> [--post --revision <revision> -u <login> -y]
	local usage='Usage: gh pr-review preview <PR-URL> <id> [--post --revision <revision> -u <login> -y]'
	if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
		echo "$usage"
		return 0
	fi
	local target=${1:-} id=${2:-} post=false yes=false revision="" login="" snapshot actual_revision rounds pr clone
	local base_tip reviewed_base merge_base
	local PR_KEY SESSION_DIR RECORD_FILE POSTED_RECORD REVIEW DECISION HEAD_SHA ME ROUNDS_ME NOW_IDS
	local CLONE_LOCK=""
	if [[ -z "$(url_api_host "$target")" ]] || ! preview_id_valid "$id"; then
		echo "$usage" >&2
		return 1
	fi
	shift 2
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--post)
			post=true
			shift
			;;
		-y | --yes)
			yes=true
			shift
			;;
		--revision)
			revision=${2:-}
			shift 2 || return 1
			;;
		-u | --user)
			login=${2:-}
			shift 2 || return 1
			;;
		*)
			echo "$usage" >&2
			return 1
			;;
		esac
	done
	resolve_target "$target"
	local host
	host=$(host_key "$GH_HOST_NAME") && PR_KEY=$(pr_key "$host" "$OWNER" "$REPO" "$PR_NUM") &&
		PR_STATE_DIR=$(pr_state_dir "$host" "$OWNER" "$REPO" "$PR_NUM") || return 1
	SESSION_DIR="$PR_STATE_DIR/preview-job-$id"
	if [[ "$post" == true ]]; then
		if [[ "$yes" != true || ! "$revision" =~ ^[a-f0-9]{64}$ || -z "$login" ]]; then
			echo "$usage" >&2
			return 1
		fi
		pr_lock || return 1
	elif [[ "$yes" == true || -n "$revision" || -n "$login" ]]; then
		echo "$usage" >&2
		return 1
	fi
	snapshot=$(read_review_preview "$SESSION_DIR" "$PR_KEY") || return 1
	if ! actual_revision=$(printf '%s' "$snapshot" | dash_sha256 -); then
		echo "Error: could not compute a revision for the saved preview; check that shasum or sha256sum is installed." >&2
		return 1
	fi
	if [[ "$post" == false ]]; then
		jq -c --arg revision "$actual_revision" '{account, decision, head, body, revision: $revision}' <<<"$snapshot"
		return
	fi
	if [[ "$actual_revision" != "$revision" ]]; then
		echo "Error: the saved review changed since it was shown; nothing was posted." >&2
		return 7
	fi
	if [[ "$(jq -r .account <<<"$snapshot")" != "$login" ]]; then
		echo "Error: this preview belongs to a different GitHub account; nothing was posted." >&2
		return 1
	fi
	use_gh_user "$login" "$GH_API_HOST"
	ME=$(operator_login "$GH_API_HOST") || return 1
	if [[ "$ME" != "$login" ]]; then
		echo "Error: GitHub is using a different account than this preview; nothing was posted." >&2
		return 1
	fi
	# Read by rounds_now (lib/review-post.sh).
	# shellcheck disable=SC2034
	ROUNDS_ME=$ME
	HEAD_SHA=$(jq -r .head <<<"$snapshot")
	DECISION=$(jq -r .decision <<<"$snapshot")
	if ! rounds=$(rounds_now) || ! NOW_IDS=$(jq -c 'map(.review_id)' <<<"$rounds"); then
		echo "Error: could not verify the PR's round history; nothing was posted." >&2
		return 1
	fi
	if [[ "$NOW_IDS" != "$(jq -c .round_ids <<<"$snapshot")" ]]; then
		echo "Error: the PR's review rounds changed since this preview; generate a new preview. Nothing was posted." >&2
		return 6
	fi
	if ! pr=$(gh pr view "$PR_NUM" --repo "$GH_API_HOST/$OWNER/$REPO" \
		--json state,headRefOid,baseRefName,baseRefOid,author); then
		echo "Error: could not verify the PR before posting; nothing was posted." >&2
		return 1
	fi
	if ! jq -e --arg head "$HEAD_SHA" --arg base "$(jq -r .base_ref <<<"$snapshot")" --arg me "$ME" \
		--arg decision "$DECISION" '.state == "OPEN" and .headRefOid == $head and .baseRefName == $base and
			(.author.login | type == "string" and length > 0) and (.author.login != $me or $decision == "comment")' \
		<<<"$pr" >/dev/null; then
		echo "Error: the PR changed or is no longer open; generate a new preview. Nothing was posted." >&2
		return 1
	fi
	# The saved record has the merge base of the reviewed diff, not the base branch tip. Comparing the current tip
	# with the same head tolerates unrelated advances of the base branch but catches rebases and force-pushes.
	base_tip=$(jq -r '.baseRefOid // empty' <<<"$pr")
	reviewed_base=$(jq -r '.record.base_sha // empty' <<<"$snapshot")
	local oid='^([a-f0-9]{40}|[a-f0-9]{64})$'
	if [[ ! "$base_tip" =~ $oid || ! "$reviewed_base" =~ $oid ]] ||
		! merge_base=$(gh api --hostname "$GH_API_HOST" "repos/$OWNER/$REPO/compare/$base_tip...$HEAD_SHA?per_page=1" \
			--jq '.merge_base_commit.sha // empty') || [[ ! "$merge_base" =~ $oid ]]; then
		echo "Error: could not verify the PR's merge base; nothing was posted." >&2
		return 1
	fi
	if [[ "$merge_base" != "$reviewed_base" ]]; then
		echo "Error: the PR's merge base changed since this preview; generate a new preview. Nothing was posted." >&2
		return 1
	fi
	REVIEW=$(jq -r .body <<<"$snapshot")
	RECORD_FILE="$SESSION_DIR/round.json"
	POSTED_RECORD="$RECORD_FILE.posted"
	jq --arg decision "$DECISION" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.record
		| .decision = $decision | .posted_at = $at | .preview = false
		| if (.later // [] | length) > 0 then .follow_up = {items: []} else . end' \
		<<<"$snapshot" >"$POSTED_RECORD" || return 1
	if [[ "$DECISION" == approve ]] && ! no_open_critical "$POSTED_RECORD"; then
		echo "Error: the saved review cannot safely approve this PR; nothing was posted." >&2
		return 1
	fi
	submit_review || return 1
	local round
	round=$(jq -r '.record.round' <<<"$snapshot")
	clone=$(jq -r '.clone // empty' <<<"$snapshot")
	if [[ -n "$clone" ]] && ! (clone_lock "$clone" "$PR_KEY" &&
		trap 'lock_release "$CLONE_LOCK" || true' EXIT && mark_round "$clone" "$PR_KEY" "$round" "$HEAD_SHA" "$reviewed_base"); then
		echo "Warning: could not keep pins for round $round in $clone." >&2
	fi
	SESSION_DIR=$(run_dir_finish "$SESSION_DIR" "$round")
	echo "    Session: $SESSION_DIR"
}
