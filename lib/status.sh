#!/usr/bin/env bash
# The `gh pr-review status` subcommand: the open PRs that involve an account, with their rounds, loop label and whose
# turn it is. Read-only: no lock, clone or write. Functions only; the rules are in lib/status.jq.

# PRs per GraphQL query for their data.
STATUS_BATCH=20

# One page of up to 100 PR IDs for a search; gh --paginate follows endCursor.
# shellcheck disable=SC2016 # $q etc. are GraphQL variables, not shell ones
STATUS_SEARCH_QUERY='query($q: String!, $endCursor: String) {
  search(query: $q, type: ISSUE, first: 100, after: $endCursor) {
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { id } } } }'

# What status reads of each PR. Reviews past the first 100 are read with fetch_reviews instead (status_account).
# shellcheck disable=SC2016 # $ids is a GraphQL variable
STATUS_PR_QUERY='query($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest {
  id number url title isDraft repository { nameWithOwner } additions deletions changedFiles createdAt updatedAt
  reviewDecision headRefOid
  author { __typename login }
  commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } }
  reviewRequests(first: 20) { nodes { requestedReviewer {
    ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { slug } } } }
  reviews(first: 100) { totalCount nodes {
    fullDatabaseId state submittedAt authorAssociation body commit { oid } author { __typename login } } }
  reviewThreads(first: 100) { nodes { isResolved isOutdated } }
  comments(last: 100) { nodes { createdAt body author { __typename login } } } } } }'

# Notes the account's first error (status_account prints it in the account's entry) and prints it.
status_error() { # <message>
	[[ -n "$STATUS_ERROR" ]] || STATUS_ERROR=$1
	echo "Error: $1" >&2
}

# Prints the review worktree that the PR's pr.json names, or nothing when it names none or there is no pr.json. Read
# without the PR's lock: a run may be changing it.
status_worktree() { # <host> <owner> <repo> <N>
	local key dir
	key=$(host_key "$1") && dir=$(pr_state_dir "$key" "$2" "$3" "$4" 2>/dev/null) && [[ -f "$dir/pr.json" ]] || return 0
	jq -r '.worktree | strings' "$dir/pr.json" 2>/dev/null || true
}

# Prints one account's part of the status as one JSON object, {account: {host, user, ok, error}, hidden, prs}: the open
# PRs that <user> authored, was asked to review or reviewed on <host>, each with its roles (author, reviewer: review
# requested, reviewed). A step that fails is the account's error (ok false), and what could be read is still printed.
# Runs in a subshell: the account's token stays in it. API calls: one for the login (none with <user>), one per role
# and 100 PRs found, one per STATUS_BATCH PRs, and one per PR with more than 100 reviews.
status_account() ( # <host> <user, empty: the active account> <all:true|false> <stale-days>
	local host=$1 me=$2 tmp token role q out batch node info h o r n more reviews records worktree
	STATUS_ERROR=""
	tmp=$(mktemp -d) || exit 1
	: >"$tmp/roles.jsonl"
	: >"$tmp/nodes.jsonl"
	: >"$tmp/prs.jsonl"
	if [[ -n "$me" ]]; then
		if token=$(gh auth token --hostname "$host" --user "$me" 2>/dev/null) && [[ -n "$token" ]]; then
			export GH_TOKEN="$token" GH_ENTERPRISE_TOKEN="$token"
		else
			status_error "no gh login for '$me' on $host — see: gh auth status"
		fi
	elif ! me=$(operator_login "$host"); then
		STATUS_ERROR="could not read the account's login on $host"
	fi
	if [[ -z "$STATUS_ERROR" ]]; then
		for role in author reviewer reviewed; do
			case "$role" in
			author) q="author:$me" ;;
			reviewer) q="review-requested:$me" ;;
			*) q="reviewed-by:$me" ;;
			esac
			gh api graphql --hostname "$host" --paginate -f query="$STATUS_SEARCH_QUERY" \
				-f q="is:pr is:open archived:false $q" |
				jq -c -s --arg role "$role" '.[].data.search.nodes[] | select(.id != null) | {id, role: $role}' \
					>>"$tmp/roles.jsonl" || status_error "could not search the PRs of $me on $host ($q)"
		done
	fi
	while IFS= read -r batch; do
		[[ -n "$batch" ]] || continue
		# A PR gone since the search is a null node, and gh fails on it: the other nodes still count.
		out=$(jq -cn --arg q "$STATUS_PR_QUERY" --argjson ids "$batch" '{query: $q, variables: {ids: $ids}}' |
			gh api graphql --hostname "$host" --input - 2>/dev/null) || true
		jq -c -s 'if length == 1 and (.[0].data.nodes | type) == "array" then .[0].data.nodes[] | select(. != null)
			else error("no data") end' <<<"$out" >>"$tmp/nodes.jsonl" 2>/dev/null ||
			status_error "could not read the data of $(jq -r length <<<"$batch") PRs on $host"
	done < <(jq -c -s --argjson n "$STATUS_BATCH" 'map(.id) | unique | range(0; length; $n) as $i | .[$i:$i + $n]' \
		"$tmp/roles.jsonl")
	while IFS= read -r node <&3; do
		info=$(jq -r '[(.url | sub("^https?://"; "") | split("/") | .[0, 1, 2]), .number,
			(.reviews.totalCount > (.reviews.nodes | length))] | @tsv' <<<"$node") || continue
		IFS=$'\t' read -r h o r n more <<<"$info"
		if [[ "$more" == true ]]; then
			reviews=$(fetch_reviews "$h" "$o" "$r" "$n") || {
				status_error "could not read the reviews of $o/$r#$n"
				continue
			}
		else
			reviews=$(jq -c -L "${LIB_DIR:?}" 'include "status"; [.reviews.nodes[] | status_review]' <<<"$node") || {
				status_error "could not read the reviews of $o/$r#$n"
				continue
			}
		fi
		records=$(round_records "$h" "$o" "$r" "$n" "$me" <<<"$reviews") || {
			status_error "could not read the rounds of $o/$r#$n"
			continue
		}
		worktree=$(status_worktree "$h" "$o" "$r" "$n")
		printf '%s\n%s\n%s\n' "$node" "$reviews" "$records" |
			jq -c -s --arg wt "$worktree" '{node: .[0], reviews: .[1], records: .[2],
				worktree: (if $wt == "" then null else $wt end)}' >>"$tmp/prs.jsonl"
	done 3<"$tmp/nodes.jsonl"
	# Each PR's loop check, as rounds gives it: a review or comment since the last round lifts a stop (lifted_since).
	jq -n -c -L "${LIB_DIR:?}" --slurpfile prs "$tmp/prs.jsonl" --slurpfile roles "$tmp/roles.jsonl" \
		--arg host "$host" --arg keyhost "$(host_key "$host" || printf '%s' "$host")" --arg me "$me" \
		--arg failure "$STATUS_ERROR" --argjson all "$3" --argjson days "$4" '
		include "loop"; include "records"; include "status";
		[$prs[] | . as $p | status_author as $login
			| .loop = ($p.records | loop_decide({}; $p.node | status_size; $p.node.headRefOid; $p.records != [] and
				($p | status_reviews + status_comments | any(.[]; lifts_stop($p.records[-1].posted_at // ""; $login)))))]
		| status_account(.; $roles; $host; $keyhost; $me; $failure; $all; $days)'
	rm -rf "$tmp"
)

cmd_status() { # [--json] [--all] [--stale-days <n>] [-u <login>]
	local as_json=false all=false days=30 user="${GH_PR_REVIEW_USER:-}" host="${GH_HOST:-github.com}" parts status
	local usage="Usage: gh pr-review status [--json] [--all] [--stale-days <n>] [-u <login>]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			as_json=true
			shift
			;;
		--all)
			all=true
			shift
			;;
		--stale-days)
			[[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || {
				echo "Error: --stale-days requires a number of days" >&2
				return 1
			}
			days=$((10#$2))
			shift 2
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
			echo "The open PRs you authored, were asked to review or reviewed, with their rounds, loop label and whose"
			echo "turn it is. Bots and PRs without an update for --stale-days (default 30) are hidden; --all shows them."
			return 0
			;;
		*)
			echo "Unknown option for status: $1" >&2
			echo "$usage" >&2
			return 1
			;;
		esac
	done
	# One account on one host for now; more accounts are more parts.
	parts=$(status_account "$host" "$user" "$all" "$days")
	status=$(jq -s -L "${LIB_DIR:?}" 'include "status"; status_merge(null)' <<<"$parts") || return 1
	if [[ "$as_json" == true ]]; then
		printf '%s\n' "$status"
	else
		jq -r -L "${LIB_DIR:?}" 'include "status"; status_table' <<<"$status"
	fi
	jq -e '.accounts != [] and all(.accounts[]; .ok)' <<<"$status" >/dev/null || return 1
}
