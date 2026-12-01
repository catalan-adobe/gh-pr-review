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

# Prints the rounds' reviews as a JSON array of strings, one per round: the body of each GitHub review (the reviews of
# rounds_model's output on stdin), what reviewers see, without the marker lines gh-pr-review writes into it, wherever
# they are: every line that is only an HTML comment starting "<!-- gh-pr-review" and a space or colon (the generated
# header, the round marker, the code-review boundary). A line that only quotes one, among other text, stays.
round_review_bodies() { # < model-json
	jq -c '[.reviews[] | .body // "" | sub("\n+$"; "") | split("\n")
		| map(select(sub("\\s+$"; "") | test("^<!-- gh-pr-review[ :].*-->$") | not)) | join("\n")]'
}

cmd_show() { # <PR-URL | PR-number> --json [-u <login>]
	local target="" as_json=false user="${GH_PR_REVIEW_USER:-}" usage model pr host bodies since=""
	local n=0 previous="" head commits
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
	# The login of the PR's host: a github.com one for a bare number.
	use_gh_user "$user" "$(url_api_host "$target")"
	resolve_target "$target"

	# The reviews stay in memory (rounds_model true): an interrupted show leaves no review body on disk.
	if ! model=$(rounds_model true) || ! pr=$(fetch_pr_threads "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM"); then
		return 1
	fi
	bodies=$(round_review_bodies <<<"$model") || {
		echo "Error: could not read the reviews of $OWNER/$REPO#$PR_NUM." >&2
		return 1
	}
	host=$(host_key "$GH_HOST_NAME") || host=$(tr '[:upper:]' '[:lower:]' <<<"$GH_HOST_NAME")
	# The commits since round n-1, as a list of numbers and nulls: null for round 1.
	while IFS= read -r head; do
		n=$((n + 1))
		commits=null
		[[ "$n" == 1 ]] || commits=$(commits_between "$GH_API_HOST" "$OWNER" "$REPO" "$previous" "$head")
		previous="$head"
		since="${since:+$since,}$commits"
	done < <(jq -r '.records[] | .head_sha // ""' <<<"$model")
	printf '%s\n%s\n%s\n' "$model" "$pr" "$bodies" | jq -s --arg host "$host" --argjson n "$PR_NUM" \
		--argjson since "[$since]" '
		.[0] as $m | .[1] as $pr | .[2] as $bodies
		| {schema: 1, key: "\($host)/\($pr.name)#\($n)", description: $pr.description,
			rounds: [range(0; $m.records | length) as $i
				| $m.records[$i] + {body: $bodies[$i], commits_since: $since[$i]}],
			decision: $m.decision, ignored: $m.ignored, threads: $pr.threads}'
}
