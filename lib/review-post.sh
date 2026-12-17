#!/usr/bin/env bash
# Shared posting helpers for an immediate round and a review saved for confirmation.

# The PR's round records now, read again just before posting (one retry). Fails when GitHub can't say.
rounds_now() {
	local try
	for try in 1 2; do
		fetch_round_records "$GH_API_HOST" "$GH_HOST_NAME" "$OWNER" "$REPO" "$PR_NUM" "${ROUNDS_ME:-}" 2>/dev/null &&
			return 0
		[[ "$try" == 2 ]] || sleep 1
	done
	return 1
}

# The PR's head commit now, read again just before posting (one retry). Fails when GitHub can't say.
pr_head_now() {
	local json try
	for try in 1 2; do
		if json=$(gh pr view "$PR_NUM" --repo "$GH_API_HOST/$OWNER/$REPO" --json headRefOid 2>/dev/null) &&
			jq -er '.headRefOid | strings | select(. != "")' <<<"$json" 2>/dev/null; then
			return 0
		fi
		[[ "$try" == 2 ]] || sleep 1
	done
	return 1
}

# After the post request failed: true when the review is on the PR all the same (the request reached GitHub, the
# answer did not come back). That is exactly one review that was not a round at the final re-read (its ID is not in
# NOW_IDS), by this user, on the reviewed commit, in the state the event gives, with the body post.json sent (CRLF
# and trailing whitespace aside). Another review by the same account on the same commit is not this one. One read;
# anything in doubt (no login, a failed read, no match or several) is false.
review_landed() {
	local json
	[[ -n "${ME:-}" ]] || return 1
	json=$(gh api --hostname "$GH_API_HOST" --paginate "repos/$OWNER/$REPO/pulls/$PR_NUM/reviews" 2>/dev/null) ||
		return 1
	jq -se --arg me "$ME" --arg commit "$HEAD_SHA" --argjson before "${NOW_IDS:-null}" \
		--slurpfile post "${SESSION_DIR}/post.json" '
		def norm: gsub("\r\n"; "\n") | gsub("[ \t]+\n"; "\n") | sub("\\s+$"; "");
		($post[0].body | norm) as $body
		| ({APPROVE: "APPROVED", REQUEST_CHANGES: "CHANGES_REQUESTED", COMMENT: "COMMENTED"}[$post[0].event]) as $state
		| [add // [] | .[] | select(.id as $id | ($id | type == "number") and all($before[]; . != $id))
			| select(.user.login == $me and .commit_id == $commit and .state == $state
				and (.body | type == "string") and (.body | norm) == $body)]
		| length == 1' <<<"$json" >/dev/null 2>&1
}

# True only when a successful read of the record file shows that its round has no open Critical finding:
# counts.critical is the number 0 (a record without that count: counts.open_blocking, Critical plus Important, is the
# number 0). Open Important and Minor findings do not stop an approve: they are follow-ups. A nonzero count, an unknown
# one (a code review read from its Markdown without a severity section), a missing file or a failed read is false: an
# automatic approve needs this to succeed.
no_open_critical() { # <record-file>
	jq -e '.counts as $c | if ($c.critical | type) == "number" then $c.critical == 0
		else ($c.open_blocking | type) == "number" and $c.open_blocking == 0 end' "$1" >/dev/null 2>&1
}

# Why an automatic approve became a comment, after no_open_critical failed on the record file: its open Critical
# findings when it shows a number other than 0, else an unknown count (as when the check itself failed).
criticals_note() { # <record-file>
	local n
	if n=$(jq -er '.counts.critical | numbers | select(. != 0)' "$1" 2>/dev/null); then
		echo "But ${n} Critical findings are still open: posting as comment, not approve."
	else
		echo "The review's Critical findings are unknown: posting as comment, not approve."
	fi
}

# Puts <line> in REVIEW right after the review's head (the progress lines, or the loop line) when there is one, so the
# head stays first; at the top otherwise.
review_note() { # <line>
	if [[ -n "${REVIEW_HEAD:-}" && "$REVIEW" == "$REVIEW_HEAD"$'\n\n'* ]]; then
		REVIEW=$(printf '%s\n\n%s\n\n%s' "$REVIEW_HEAD" "$1" "${REVIEW:${#REVIEW_HEAD}+2}")
	else
		REVIEW=$(printf '%s\n\n%s' "$1" "$REVIEW")
	fi
}

# The final record: round.json as posted, with DECISION, built and checked here. Only a record that passes is
# posted: a preview that went missing, empty or invalid since it was written is no record.
posted_record() {
	POSTED_RECORD=""
	[[ -n "${RECORD_FILE:-}" ]] || return 0
	if [[ -s "$RECORD_FILE" ]] &&
		jq --arg decision "$DECISION" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			'.decision = $decision | .posted_at = $at | .preview = false' "$RECORD_FILE" >"$RECORD_FILE.posted" 2>/dev/null &&
		jq -e 'type == "object" and (.round | type == "number") and (.counts | type == "object")' \
			"$RECORD_FILE.posted" >/dev/null 2>&1; then
		POSTED_RECORD="$RECORD_FILE.posted"
	else
		echo "Warning: could not write the posted round record; the review is posted without it." >&2
		rm -f "$RECORD_FILE.posted"
	fi
}

decide_review() {
	local VERDICT
	if [[ -z "$DECISION" && "${APPROACH_VERDICT:-}" == rethink ]]; then
		DECISION=request-changes
		echo "Approach: rethink → ${DECISION}"
	fi
	# Read by the immediate-post caller: did a person choose the event, or did the verdict?
	# shellcheck disable=SC2034
	AUTO_DECISION=false
	if [[ -z "$DECISION" ]]; then
		# shellcheck disable=SC2034
		AUTO_DECISION=true
		VERDICT=$(last_verdict 'ready to merge' "$CODE_REVIEW")
		# A yes, bare or qualified ("yes, with fixes"), approves: the open Important and Minor findings are follow-ups.
		# A no requests changes; anything else comments.
		case "$(normalize_ready "$VERDICT")" in
		yes | yes-with-fixes) DECISION=approve ;;
		no) DECISION=request-changes ;;
		*) DECISION=comment ;;
		esac
		echo "Verdict: ${VERDICT:-not found} → ${DECISION}"
		# The record wins over a "Yes" while Critical findings are still open.
		if [[ "$DECISION" == approve && -n "${RECORD_FILE:-}" ]] &&
			jq -e '.ready_overridden == true' "$RECORD_FILE" >/dev/null 2>&1; then
			DECISION=comment
			echo "    but $(jq -r '.counts.critical' "$RECORD_FILE") Critical findings are still open → ${DECISION}"
		# An approval says the findings were checked; without a record nothing can show that, so only comment. Nor
		# can a record that does not show 0 open Critical findings (no_open_critical), whatever the lookup above said.
		elif [[ "$DECISION" == approve && -z "${RECORD_FILE:-}" ]]; then
			DECISION=comment
			echo "No round record for this review: posting as comment, not approve."
		elif [[ "$DECISION" == approve ]] && ! no_open_critical "$RECORD_FILE"; then
			DECISION=comment
			criticals_note "$RECORD_FILE"
		fi
	fi
}

review_promoted_items() {
	jq -r '.promoted | map("**\(.id)** · \(.severity // "" | (.[0:1] | ascii_upcase) + .[1:])"
			+ (if (.file | type) == "string" then " · `\(.file)\(if .line then ":\(.line)" else "" end)`" else "" end))
			| join("; ")'
}

review_promoted_note() {
	if [[ -n "$1" ]]; then
		if [[ "$1" == *";"* ]]; then
			review_note "**Still open:** ${1} are listed under Later below, but stay open findings of this PR: they are not follow-ups."
		else
			review_note "**Still open:** ${1} is listed under Later below, but stays an open finding of this PR: it is not a follow-up."
		fi
	fi
}

submit_review() {
	local MARKER COMMENT EVENT
	MARKER=""
	if [[ -n "$POSTED_RECORD" ]]; then
		# The marker is sized for the exact body below: header, newline, marker, newline, review.
		if ! MARKER=$(marker_line "$POSTED_RECORD" "$REVIEW"); then
			MARKER=""
			echo "Warning: could not write the round marker; posting the review without it." >&2
		elif [[ -z "$MARKER" ]]; then
			echo "Warning: the review leaves no room for its round marker; posting it without one." >&2
			# Not RECORD_FILE's path: the run folder is renamed once posted. The final one is printed at the end.
			echo "    round.json keeps the full record, in the run folder printed at the end (Session: …)." >&2
		fi
		[[ -z "$MARKER" ]] || MARKER+=$'\n'
	elif [[ -n "${FALLBACK_RECORD:-}" ]]; then
		MARKER=$(marker_line "$FALLBACK_RECORD" "$REVIEW" 2>/dev/null) || MARKER=""
		[[ -z "$MARKER" ]] || MARKER+=$'\n'
	fi
	COMMENT=$(printf '<!-- gh-pr-review generated -->\n%s%s' "$MARKER" "$REVIEW")

	case "$DECISION" in
	approve) EVENT=APPROVE ;;
	request-changes) EVENT=REQUEST_CHANGES ;;
	*) EVENT=COMMENT ;;
	esac
	# Bound to the reviewed commit, so a push while the review ran is still unreviewed. The body goes through a file.
	printf '%s' "$COMMENT" | jq -Rs --arg commit "$HEAD_SHA" --arg event "$EVENT" \
		'{commit_id: $commit, event: $event, body: .}' >"${SESSION_DIR}/post.json" || return 1
	if ! gh api --hostname "$GH_API_HOST" --method POST "repos/$OWNER/$REPO/pulls/$PR_NUM/reviews" \
		--input "${SESSION_DIR}/post.json" >/dev/null; then
		# An error does not always mean nothing was posted: the answer can be lost after GitHub took the review.
		if review_landed; then
			echo "Warning: GitHub answered with an error, but the review is on the PR: it was posted." >&2
		else
			echo "Error: could not confirm whether the review was posted; run" \
				"\`gh pr-review rounds https://${GH_HOST_NAME}/${OWNER}/${REPO}/pull/${PR_NUM}\` before retrying." >&2
			return 1
		fi
	fi
	if [[ -n "$POSTED_RECORD" ]] && ! mv "$POSTED_RECORD" "$RECORD_FILE"; then
		echo "Warning: the review was posted, but could not save the posted round record." >&2
	fi
	if ! printf '%s\n' "$COMMENT" >"${SESSION_DIR}/posted.md"; then
		echo "Warning: the review was posted, but could not save posted.md." >&2
	fi
	echo "✓  Posted → https://${GH_HOST_NAME}/${OWNER}/${REPO}/pull/${PR_NUM}"
}
