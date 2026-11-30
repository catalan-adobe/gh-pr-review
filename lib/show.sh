#!/usr/bin/env bash
# The `gh pr-review show <PR> --json` subcommand: one PR in full, as the terminal dashboard reads it. Functions only.

# Prints {name, description, threads} for a PR from one GraphQL query, paginated by 100 threads: the repository's
# name as GitHub spells it (owner/repo), the PR's body (null when empty), and its review threads as {path, line, state,
# author, comments, body}. state is resolved, else outdated, else open; line is the original line of a thread whose
# line is gone; author and body are the first comment's, comments the thread's comment count. Fails (1) with a
# message, printing nothing, when the query fails or finds no PR.
fetch_pr_threads() { # <host> <owner> <repo> <N>
	local pages
	# shellcheck disable=SC2016 # $owner, $name, $number and $endCursor are GraphQL variables
	if ! pages=$(gh api graphql --hostname "$1" --paginate -f owner="$2" -f name="$3" -F number="$4" -f query='
		query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
		  repository(owner: $owner, name: $name) { nameWithOwner pullRequest(number: $number) { body
		    reviewThreads(first: 100, after: $endCursor) {
		      pageInfo { hasNextPage endCursor }
		      nodes { path line originalLine isResolved isOutdated
		        comments(first: 1) { totalCount nodes { author { login } body } } } } } } }') ||
		! jq -cse '(.[0].data.repository | select(.pullRequest != null)) as $r
			| {name: $r.nameWithOwner, description: ($r.pullRequest.body | if . == "" then null else . end),
				threads: [.[].data.repository.pullRequest.reviewThreads.nodes[] | .comments.nodes[0] as $first
					| {path, line: (.line // .originalLine),
						state: (if .isResolved then "resolved" elif .isOutdated then "outdated" else "open" end),
						author: $first.author.login?, comments: .comments.totalCount, body: $first.body?}]}' \
			<<<"$pages"; then
		echo "Error: could not fetch the description and review threads of $2/$3#$4 (check gh auth and network)." >&2
		return 1
	fi
}

# Prints the commits from <previous-head> to <head>, as GitHub's compare counts them (one call), or null when that
# can't be told: a SHA that is missing or not one, a compare that fails (a commit GitHub no longer has), or a head
# that is not ahead of the previous one (a force-push made them diverge, or moved the branch back).
commits_between() { # <host> <owner> <repo> <previous-head> <head>
	local sha='^[0-9a-f]{7,40}$' n
	if [[ ! "$4" =~ $sha || ! "$5" =~ $sha ]]; then
		echo null
	elif [[ "$4" == "$5" ]]; then
		echo 0
	elif n=$(gh api --hostname "$1" "repos/$2/$3/compare/$4...$5?per_page=1" \
		--jq 'if .status == "ahead" or .status == "identical" then .ahead_by else null end' 2>/dev/null) &&
		[[ "$n" =~ ^[0-9]+$ ]]; then
		echo "$n"
	else
		echo null
	fi
}

# Prints a round's posted review as a JSON string, without gh-pr-review's marker lines (the generated header and the
# round marker): <posted-file>, the review as this machine posted it, when its first two lines are the GitHub
# review's (so it is that review, not another run's posted under the same round), else the GitHub review's body (a
# REST review object on stdin).
round_review_body() { # <posted-file | ""> < review-json
	jq -c -L "${LIB_DIR:?}" --rawfile posted "${1:-/dev/null}" 'include "records";
		def lines: sub("\n+$"; "") | split("\n");
		(.body // "" | lines) as $github | ($posted | lines) as $local
		| if ($local | length) > 0 and $local[0:2] == $github[0:2] then $local else $github end
		| if (.[0] // "" | sub("\\s+$"; "")) == generated_header then .[1:] else . end
		| if (.[0] // "" | startswith("<!-- gh-pr-review:round ")) then .[1:] else . end
		| join("\n")'
}

cmd_show() { # <PR-URL | PR-number> --json [-u <login>]
	local target="" as_json=false user="${GH_PR_REVIEW_USER:-}" usage reviews_file model pr host dir extra
	local extras='[]' n=0 previous="" round head review posted since
	usage="Usage: gh pr-review show <PR-URL | PR-number> --json [-u <login>]"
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
			echo "$usage"
			echo "One PR in full, as JSON for the dashboard: its rounds (as rounds --json, each with its review and the"
			echo "commits since the previous round), the loop decision, its description and its review threads."
			return 0
			;;
		-*)
			echo "Unknown option for show: $1" >&2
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
	if [[ -z "$target" || "$as_json" != true ]]; then
		echo "$usage" >&2
		[[ -z "$target" ]] || echo "show prints JSON only. For a person: gh pr-review rounds $target" >&2
		return 1
	fi
	use_gh_user "$user"
	resolve_target "$target"

	reviews_file=$(mktemp) || return 1
	if ! model=$(rounds_model "$reviews_file") ||
		! pr=$(fetch_pr_threads "$GH_HOST_NAME" "$OWNER" "$REPO" "$PR_NUM"); then
		rm -f "$reviews_file"
		return 1
	fi
	# The round folders of this machine's runs (lib/state.sh), only read: a PR never reviewed here has none.
	host=$(host_key "$GH_HOST_NAME") || host=$(tr '[:upper:]' '[:lower:]' <<<"$GH_HOST_NAME")
	dir=$(pr_state_dir "$host" "$OWNER" "$REPO" "$PR_NUM" 2>/dev/null) || dir=""
	# Round n's review is line n of reviews_file (fetch_round_records): its body, and the commits since round n-1.
	while IFS=$'\t' read -r round head; do
		n=$((n + 1))
		review=$(sed -n "${n}p" "$reviews_file")
		posted=""
		[[ -z "$dir" || ! -f "$dir/round-$round/posted.md" ]] || posted="$dir/round-$round/posted.md"
		since=null
		[[ "$n" == 1 ]] || since=$(commits_between "$GH_HOST_NAME" "$OWNER" "$REPO" "$previous" "$head")
		previous="$head"
		if ! extra=$(round_review_body "$posted" <<<"$review" |
			jq -c --argjson since "$since" '{body: ., commits_since: $since}') ||
			! extras=$(printf '%s\n%s\n' "$extras" "$extra" | jq -cs '.[0] + [.[1]]'); then
			echo "Error: could not read the review of round $round." >&2
			rm -f "$reviews_file"
			return 1
		fi
	done < <(jq -r '.records[] | [.round, (.head_sha // "")] | @tsv' <<<"$model")
	rm -f "$reviews_file"
	printf '%s\n%s\n%s\n' "$model" "$pr" "$extras" | jq -s --arg host "$host" --argjson n "$PR_NUM" '
		.[0] as $m | .[1] as $pr | .[2] as $extras
		| {schema: 1, key: "\($host)/\($pr.name)#\($n)", description: $pr.description,
			rounds: [range(0; $m.records | length) as $i | $m.records[$i] + $extras[$i]],
			decision: $m.decision, ignored: $m.ignored, threads: $pr.threads}'
}
