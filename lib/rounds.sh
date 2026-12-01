#!/usr/bin/env bash
# A PR's review rounds, read from GitHub, and the `gh pr-review rounds` subcommand. Functions only.

# Prints the PR's round records as a JSON array, oldest first: the hidden marker of each gh-pr-review review, or a
# record rebuilt from the review's Markdown (backfill) when the review has no marker, or one without the full counts
# (complete_marker in lib/records.jq). A generated review is one whose first line is the generated marker
# (is_generated_review in lib/records.jq). GitHub's facts win over the marker's: the round is the review's position
# in submission order, posted_at its submission time, head_sha the commit it was posted on, reviewer its author and
# review_id its GitHub review ID, so two reviews posted at once can't both be round K, nor both give out the same new
# finding IDs (reconcile_record in lib/records.jq).
# Only trusted reviews are rounds (trusted_review in lib/records.jq): by an owner, member or collaborator of the repo,
# or by <me>, the account running the tool (empty when unknown). The other generated reviews are left out, and listed
# in <ignored-out> when given: a JSON array of {login, association} (ignored_line prints it for a person).
# With <with-reviews> true, it prints {records, reviews} instead: the same array, and the trusted reviews it read them
# from, one per round in round order. They stay in memory: no review body is written to a file.
# Callers run it in conditions, where errexit is off: every step checks its own status, and the result is checked
# (an array of records, each with a round number) before it is printed. Any failure prints nothing and returns 1.
# <api-host> is the host gh is given (GH_API_HOST, gh_api_host); <host> the one the records name (pr.host), the PR's
# host as given (GH_HOST_NAME), as in the record a run writes.
fetch_round_records() { # <api-host> <host> <owner> <repo> <N> [<me>] [<ignored-out>] [<with-reviews>]
	local reviews api=$1
	shift
	reviews=$(fetch_reviews "$api" "$2" "$3" "$4") || return 1
	round_records "$@" <<<"$reviews"
}

# Prints the PR's reviews as one JSON array of GitHub's REST review objects, every page, or fails (1) with an error.
fetch_reviews() { # <host> <owner> <repo> <N>
	gh api --hostname "$1" --paginate "repos/$2/$3/pulls/$4/reviews" | jq -cs 'add // []' || {
		echo "Error: could not fetch the reviews of $2/$3#$4 (check gh auth and network)." >&2
		return 1
	}
}

# fetch_round_records without the fetch: the PR's reviews come on stdin, as fetch_reviews prints them (status reads
# them from its GraphQL query in that shape), so both give the same records for the same reviews.
round_records() { # <host> <owner> <repo> <N> [<me>] [<ignored-out>] [<with-reviews>] <reviews-json on stdin>
	local me="${5:-}" generated reviews pr records='[]' previous=null round=0 review record body facts marker complete
	generated=$(jq -c -L "${LIB_DIR:?}" '
		include "records";
		map(select((.body | is_generated_review) and .state != "PENDING"))
		| sort_by([.submitted_at // "", .id // 0])
		| map({id, body, state, commit_id, submitted_at, author_association, user: {login: .user.login?}})') || {
		echo "Error: could not read the reviews of $2/$3#$4." >&2
		return 1
	}
	reviews=$(jq -c -L "${LIB_DIR:?}" --arg me "$me" 'include "records"; .[] | select(trusted_review($me))' \
		<<<"$generated") || return 1
	if [[ -n "${6:-}" ]]; then
		jq -c -L "${LIB_DIR:?}" --arg me "$me" 'include "records";
			map(select(trusted_review($me) | not) | {login: .user.login, association: .author_association})' \
			<<<"$generated" >"$6" || return 1
	fi
	pr=$(jq -cn --arg host "$1" --arg owner "$2" --arg repo "$3" --argjson number "$4" \
		'{host: $host, owner: $owner, repo: $repo, number: $number}') || return 1
	while IFS= read -r review; do
		[[ -n "$review" ]] || continue
		round=$((round + 1))
		body=$(jq -r '.body' <<<"$review") || return 1
		record=$(marker_record "$body") || return 1
		marker=""
		if [[ -n "$record" ]]; then
			complete=$(jq -L "${LIB_DIR:?}" 'include "records"; complete_marker' <<<"$record") || return 1
			[[ "$complete" == true ]] || marker="$record" record=""
		fi
		if [[ -z "$record" ]]; then
			# The previous record carries the history's ID floor, so backfilled IDs never restart either.
			if [[ "$previous" != null ]]; then
				previous=$(printf '%s\n%s\n' "$records" "$previous" |
					jq -cs -L "${LIB_DIR:?}" 'include "records"; .[1] + {last_ids: (.[0] | id_floor)}') || return 1
			fi
			record=$(backfill_record "$review" "$previous" "$round" "$pr") || return 1
			if [[ -n "$marker" ]]; then
				# Counts from the Markdown (source backfill), the marker's other facts, no findings list
				# (findings_dropped), and the IDs the marker held kept as the ID floor. A marker with last_ids that
				# claims its own position wrote that floor itself: it is the round's (never below the history's), and
				# counts.new is the marker's. Otherwise every finding the Markdown shows takes a new ID
				# (backfill_record), and reconcile_record numbers a round two runs claimed after the floor. The L floor
				# is the marker's and the backfill's, which reserves an L ID per item of a later round's Later list.
				# A marker that says its blocker count is unknown (marker_counts_unknown) gets null counts: its
				# Markdown may show fewer blockers than the round had.
				record=$(printf '%s\n%s\n%s\n' "$records" "$record" "$marker" |
					jq -cs -L "${LIB_DIR:?}" --argjson round "$round" 'include "records";
						.[0] as $earlier | .[2] as $m
						| ($m.round == $round and ($m.last_ids.F? | type) == "number") as $own
						| (if $own then [$m, $earlier[]] else .[1:] end) as $from
						| {F: ($from | map(_last_number("F")) | max), L: (.[1:] | map(_last_number("L")) | max)} as $ids
						| .[1] + ($m | del(.source, .findings, .later, .counts)) + {findings_dropped: true, last_ids: $ids}
						| del(.findings)
						| if $own then .counts.new = (($m.counts.new? | numbers) // null) else . end
						| if $m | marker_counts_unknown then .counts |= map_values(null) | .ready_overridden = false
						else . end') || return 1
			fi
		fi
		facts=$(jq -c '({posted_at: .submitted_at, head_sha: .commit_id, reviewer: .user.login}
			| with_entries(select(.value | type == "string" and . != "")))
			+ (if .id | type == "number" then {review_id: .id} else {} end)' <<<"$review") || return 1
		# Two runs posted at once: the later one's new IDs and first_round follow its position (reconcile_record).
		record=$(printf '%s\n%s\n' "$records" "$record" | jq -cs -L "${LIB_DIR:?}" --argjson round "$round" \
			--argjson facts "$facts" 'include "records"; .[0] as $earlier | .[1] | reconcile_record($earlier; $round)
				+ $facts + {round: $round}') || return 1
		# Records and history go through stdin: a long history must never be one process argument.
		records=$(printf '%s\n%s\n' "$records" "$record" | jq -cs '.[0] + [.[1]]') || return 1
		previous="$record"
	done <<<"$reviews"
	if ! jq -e 'type == "array" and all(.[]; type == "object" and (.round | type == "number"))' \
		<<<"$records" >/dev/null 2>&1; then
		echo "Error: could not read the rounds of $2/$3#$4 from their reviews." >&2
		return 1
	fi
	if [[ "${7:-}" == true ]]; then
		printf '%s\n%s\n' "$records" "$reviews" | jq -cs '{records: .[0], reviews: .[1:]}' || return 1
	else
		printf '%s\n' "$records"
	fi
}

# One line for a person about the generated reviews fetch_round_records left out (what it wrote to <ignored-out>), or
# nothing:  ignored: 1 generated review by @x (not a member or collaborator of the repo)
ignored_line() { # <ignored-json>
	[[ -n "$1" ]] || return 0
	jq -r 'select(type == "array" and length > 0)
		| ([.[].login | "@\(. // "ghost")"] | unique) as $who
		| "ignored: \(length) generated review\(if length == 1 then "" else "s" end) by \($who | join(", "))"
			+ (if ($who | length) == 1 then " (not a member or collaborator of the repo)"
			else " (not members or collaborators of the repo)" end)' <<<"$1"
}

# The PR's size, head and author, as `{lines, files, head, author}`.
fetch_pr_shape() { # <host> <owner> <repo> <N>
	gh pr view "$4" --repo "$1/$2/$3" --json additions,deletions,changedFiles,headRefOid,author |
		jq -c '{lines: (.additions + .deletions), files: .changedFiles, head: .headRefOid, author: .author.login}'
}

# Prints true when a person other than the PR author reviewed or commented after <time>: that lifts a loop-check
# stop. Only an identified person counts: no login (user null), GitHub's deleted-account placeholder ("ghost"), bots
# (user.type "Bot", or a login ending in [bot]) and gh-pr-review rounds do not, and neither does the PR author: on my
# own PRs, fix agents post as me and must not lift their own stop.
lifted_since() { # <host> <owner> <repo> <N> <time> <pr-author>
	local out
	# Captured first: a gh failure half-way must print one answer, not jq's partial one and then "false".
	if out=$({
		gh api --hostname "$1" --paginate "repos/$2/$3/issues/$4/comments" &&
			gh api --hostname "$1" --paginate "repos/$2/$3/pulls/$4/reviews" &&
			gh api --hostname "$1" --paginate "repos/$2/$3/pulls/$4/comments"
	} | jq -s -L "${LIB_DIR:?}" --arg since "$5" --arg author "$6" '
		include "records";
		[.[] | .[]?] | any(.[]; lifts_stop($since; $author))'); then
		printf '%s\n' "$out"
	else
		echo "Warning: could not read the PR's comments; the loop check ignores them." >&2
		echo false
	fi
}

# The login of the account running the tool, read with one retry. Its own rounds count even where it is only a
# contributor (fetch_round_records), so the history can't be checked without it: when both reads fail, it says so and
# fails. gh's own message of the last try goes to stderr: it can say why (a host gh refuses: "invalid hostname"). Only
# up to its first blank line: after a flag error, gh prints the command's usage there.
operator_login() { # <host>
	local login try
	for try in 1 2; do
		if [[ "$try" == 1 ]]; then
			login=$(gh api --hostname "$1" user --jq .login 2>/dev/null) || login=""
		else
			# gh's output goes to fd 3, the captured one, and its errors through sed to stderr; gh's status is kept.
			login=$({
				gh api --hostname "$1" user --jq .login 2>&1 >&3 3>&- | sed '/^[[:space:]]*$/,$d' >&2
				exit "${PIPESTATUS[0]}"
			} 3>&1) || login=""
		fi
		if [[ -n "$login" ]]; then
			printf '%s\n' "$login"
			return 0
		fi
		[[ "$try" == 2 ]] || sleep 1
	done
	echo "Error: could not read the account running the tool, so the round history can't be checked; check gh auth and network." >&2
	return 1
}

# Prints what `rounds --json` prints, {records, decision, ignored}, on one line, for the PR resolve_target set. Your own
# rounds count even where you are only a contributor (fetch_round_records). With <with-reviews> true, it adds reviews:
# the trusted review of each round, as fetch_round_records read it, kept in memory. Callers run it in conditions,
# where errexit is off: every step checks its own status, and any failure prints nothing and returns 1.
rounds_model() { # [<with-reviews>]
	local me ignored_file ignored fetched records shape lifted=false decision model
	me=$(operator_login "$GH_API_HOST") || return 1
	ignored_file=$(mktemp) || return 1
	if ! fetched=$(fetch_round_records "$GH_API_HOST" "$GH_HOST_NAME" "$OWNER" "$REPO" "$PR_NUM" "$me" "$ignored_file" \
		"${1:-}"); then
		rm -f "$ignored_file"
		return 1
	fi
	ignored=$(cat "$ignored_file")
	rm -f "$ignored_file"
	[[ -n "$ignored" ]] || ignored='[]'
	records="$fetched"
	if [[ "${1:-}" == true ]]; then
		records=$(jq -c .records <<<"$fetched") || return 1
	fi
	shape=$(fetch_pr_shape "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") || {
		echo "Error: could not read the size and head of $OWNER/$REPO#$PR_NUM (check gh auth and network)." >&2
		return 1
	}
	if [[ $(jq 'length' <<<"$records") -gt 0 ]]; then
		lifted=$(lifted_since "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM" \
			"$(jq -r 'last.posted_at // ""' <<<"$records")" "$(jq -r '.author // ""' <<<"$shape")")
	fi
	decision=$(loop_decide_json "$records" "$shape" "$(jq -r '.head // ""' <<<"$shape")" "$lifted") || return 1
	model=$(jq -c --argjson decision "$decision" --argjson ignored "$ignored" \
		'{records: ., decision: $decision, ignored: $ignored}' <<<"$records") || return 1
	if [[ "${1:-}" == true ]]; then
		printf '%s\n%s\n' "$model" "$fetched" | jq -cs '.[0] + {reviews: .[1].reviews}'
	else
		printf '%s\n' "$model"
	fi
}

cmd_rounds() { # <PR-URL | PR-number> [--json] [-u <login>]
	local target="" as_json=false user="${GH_PR_REVIEW_USER:-}" model records commits decision ignored
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			as_json=true
			shift
			;;
		-u | --user)
			[[ $# -ge 2 ]] || {
				echo "Error: --user requires a gh login" >&2
				return 1
			}
			user="$2"
			shift 2
			;;
		-h | --help)
			echo "Usage: gh pr-review rounds <PR-URL | PR-number> [--json] [-u <login>]"
			echo "+COMMITS: the commits dated between the previous round's review and this one's (a date window:"
			echo "a commit pushed while a review ran can count toward that review)."
			return 0
			;;
		-*)
			echo "Unknown option for rounds: $1" >&2
			return 1
			;;
		*)
			[[ -z "$target" ]] || {
				echo "Extra argument: $1" >&2
				return 1
			}
			target="$1"
			shift
			;;
		esac
	done
	[[ -n "$target" ]] || {
		echo "Usage: gh pr-review rounds <PR-URL | PR-number> [--json] [-u <login>]" >&2
		return 1
	}
	# The login of the PR's host: a github.com one for a bare number.
	use_gh_user "$user" "$(url_api_host "$target")"
	resolve_target "$target"

	model=$(rounds_model) || return 1
	if [[ "$as_json" == true ]]; then
		jq . <<<"$model"
		return 0
	fi
	records=$(jq -c '.records' <<<"$model")
	decision=$(jq -c '.decision' <<<"$model")
	ignored=$(jq -c '.ignored' <<<"$model")

	commits=$(gh api --hostname "$GH_API_HOST" --paginate "repos/$OWNER/$REPO/pulls/$PR_NUM/commits" |
		jq -cs '[add // [] | .[].commit.committer.date]')
	echo "${OWNER}/${REPO}#${PR_NUM}"
	if [[ $(jq 'length' <<<"$records") == 0 ]]; then
		echo "No gh pr-review rounds yet."
	else
		# Columns are padded here, not with column(1): no extra tool, and no locale mangling of "–".
		jq -r --argjson commits "$commits" --argjson decision "$decision" '
			def dash: if . == null or . == "" then "–" else tostring end;
			def pad($w): if $w > length then . + ([range($w - length) | " "] | add) else . end;
			. as $records
			| [["ROUND", "DATE", "COMMIT", "+COMMITS", "APPROACH", "READY", "CRIT", "IMP", "MINOR", "LABEL", "SOURCE"]]
			  + [range(0; length) as $i | $records[$i] as $r
				| (if $i == 0 then "" else ($records[$i - 1].posted_at // "") end) as $since
				| [($r.round | dash), (($r.posted_at // "") | .[5:16] | sub("T"; " ") | dash),
				   (($r.head_sha // "") | .[0:7] | dash),
				   ([$commits[] | select(. > $since and . <= ($r.posted_at // ""))] | length | tostring),
				   ($r.approach | dash), ($r.ready | dash),
				   ($r.counts.critical | dash), ($r.counts.important | dash), ($r.counts.minor | dash),
				   ($decision.labels[$i] | dash), ($r.source | dash)]]
			| (transpose | map(map(length) | max)) as $widths
			| .[] | [range(0; length) as $c | .[$c] | pad($widths[$c])] | join("  ") | sub(" +$"; "")' <<<"$records"
	fi
	ignored_line "$ignored"
	jq -r '"next round: " + ([.decision, .label, (.flags | join(" ")), .suggestion]
		| map(select(. != null and . != "")) | join(" · "))' <<<"$decision"
}
