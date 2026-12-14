#!/usr/bin/env bash
# The `gh pr-review status` subcommand: the open PRs that involve an account, with their rounds, loop label, whose
# turn it is and the next action. It takes no lock and makes no clone; it writes only its cache (status_cache_save).
# Functions only; the rules are in lib/status.jq.

# The days without an update after which a PR is stale, hidden unless --all: --stale-days's default.
STATUS_STALE_DAYS=30

# The accounts read at the same time (status_read), each with its three searches at the same time (status_account): at
# most 9 requests at once.
STATUS_JOBS=3

# PRs per GraphQL query for their data.
STATUS_BATCH=20

# The most results GitHub's search gives for one query.
STATUS_SEARCH_MAX=1000

# One page of up to 100 PRs for a search; gh --paginate follows endCursor. issueCount is how many PRs match: a search
# reads at most STATUS_SEARCH_MAX of them. Each PR comes with its updatedAt, which tells whether the cache's data of it
# still holds, and its last commit's checks, which change without moving updatedAt (status_account).
# shellcheck disable=SC2016 # $q etc. are GraphQL variables, not shell ones
STATUS_SEARCH_QUERY='query($q: String!, $endCursor: String) {
  search(query: $q, type: ISSUE, first: 100, after: $endCursor) {
    issueCount pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { id updatedAt
      commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } } } } } }'

# The cache's format, in its "schema": a cache of another one is not read.
STATUS_CACHE_SCHEMA=1

# Seconds after which the cache's data of a PR is read again, even when its updatedAt has not moved: what changes
# without moving it, as a resolved review thread may, shows that late at most.
STATUS_CACHE_MAX_AGE=3600

# Prints the highest round each PR of <host> (host_key's) has a folder for in the state folder, as one JSON object
# {"<owner>/<repo>/<N>": K} in lowercase, as pr_state_dir names the folders: a run's folder becomes round-K once its
# review is posted, so K is the last round posted from here. A PR whose cache entry was read before that round
# (local_round, status_account) is read again: GitHub's search gives a PR's new updatedAt only once it has indexed the
# change, a minute or more after a round posts. No folder: {}. A name that starts with a dot is a repository's too
# (.github): the scan matches it (dotglob, in its subshell).
status_local_rounds() { # <host>
	local dir
	dir="$(state_root)/$(tr '[:upper:]' '[:lower:]' <<<"$1")"
	(
		shopt -s dotglob
		for d in "$dir"/*/*/*/round-*; do
			n=${d##*/round-}
			[[ "$n" =~ ^[0-9]+$ && -d "$d" ]] || continue
			k=${d%/round-*}
			k=${k#"$dir"/}
			[[ "/$k/" != */./* && "/$k/" != */../* ]] || continue
			printf '%s\t%s\n' "$k" "$n"
		done
	) | jq -R -s -c 'split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: (.[1] | tonumber)})
		| group_by(.key) | map(max_by(.value)) | from_entries'
}

# What status reads of each PR. Reviews past the first 100 are read with fetch_reviews instead (status_account). The
# state leaves out a PR merged or closed since the search; the body tells a restart (status_relations in lib/status.jq).
# shellcheck disable=SC2016 # $ids is a GraphQL variable
STATUS_PR_QUERY='query($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest {
  id number url title body state isDraft repository { nameWithOwner } additions deletions changedFiles createdAt
  updatedAt reviewDecision headRefOid
  author { __typename login }
  commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } }
  reviewRequests(first: 20) { nodes { requestedReviewer { __typename
    ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { slug } } } }
  timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 20) { nodes { ... on ReviewRequestedEvent { createdAt
    requestedReviewer { ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { slug } }
  } } }
  reviews(first: 100) { totalCount nodes {
    fullDatabaseId state submittedAt authorAssociation body commit { oid } author { __typename login } } }
  reviewThreads(first: 100) { pageInfo { hasNextPage } nodes { isResolved isOutdated
    started: comments(first: 1) { nodes { author { __typename login } } }
    latest: comments(last: 10) { pageInfo { hasPreviousPage } nodes { createdAt body author { __typename login } } } } }
  comments(last: 100) { pageInfo { hasPreviousPage startCursor } nodes { createdAt body author { __typename login } } }
} } }'

# The 100 comments of a PR before a cursor, for a PR whose answer needs the comments before its last 100 (STATUS_OLDER).
# shellcheck disable=SC2016 # $id and $before are GraphQL variables
STATUS_COMMENTS_QUERY='query($id: ID!, $before: String) { node(id: $id) { ... on PullRequest {
  comments(last: 100, before: $before) {
    pageInfo { hasPreviousPage startCursor } nodes { createdAt body author { __typename login } } } } } }'

# Prints the cursor of the comments to read before the ones a PR has, or nothing. In: status_pr's input without the
# loop check. Older comments are read only for a question they can answer: on my PR whose checks don't fail, whether
# someone commented since the last push (whose turn), and on a PR whose loop check stops, whether someone commented
# since the last round (lifts_stop). Each stops at its first answer: a comment that counts, or the oldest comment read
# being from before its time. Comments come oldest first.
# shellcheck disable=SC2016 # $me etc. are jq variables
STATUS_OLDER='include "loop"; include "records"; include "status";
	. as $p | status_author as $login | status_comments as $comments
	| ($p.node.commits.nodes[0].commit // {}) as $commit
	| ($commit.committedDate // "") as $push
	| ($p.records[-1].posted_at // "") as $round
	| [(select($login == $me and $push != "" and ($commit.statusCheckRollup.state | IN("FAILURE", "ERROR") | not)
			and (any($comments[]; (.user | status_other($me)) and .created_at > $push) | not)) | $push),
		(select($p.records != [] and $round != ""
			and ($p.records | loop_decide({}; $p.node | status_size; $p.node.headRefOid; false)).decision == "stop"
			and (any(status_reviews[], $comments[], status_thread_comments[]; lifts_stop($round; $login)) | not)) | $round)]
	| min as $since
	| $p.node.comments.pageInfo
	| select($since != null and .hasPreviousPage == true and ($comments[0].created_at // "") > $since)
	| .startCursor // empty'

# Notes the account's first error (status_account prints it in the account's entry) and prints it.
status_error() { # <message>
	[[ -n "$STATUS_ERROR" ]] || STATUS_ERROR=$1
	echo "Error: $1" >&2
}

# Prints why a `gh api graphql` call failed, from its stdout, stderr and status, or fails (1) when it did not: the
# response's GraphQL errors (gh still prints the data it got, and exits 1), else what gh printed, else a response
# without data. Any error counts, a PR gone since the search (NOT_FOUND) too: the account is then incomplete.
status_gh_failure() { # <stdout-file> <stderr-file> <gh status>
	local errors nodata msg
	if ! errors=$(jq -r -s '[.[] | .errors? // [] | .[] | .message? // empty | tostring] | unique | join("; ")' "$1" \
		2>/dev/null) || ! nodata=$(jq -s 'length == 0 or any(.[]; .data? == null)' "$1" 2>/dev/null); then
		errors="" nodata=unreadable
	fi
	[[ -z "$errors" && "$nodata" == false && "$3" == 0 ]] && return 1
	msg=$errors
	[[ -n "$msg" || "$3" == 0 ]] || msg=$(sed -e 's/^gh: //' "$2" | tr -s '\n' ' ' | sed -e 's/ *$//')
	if [[ -z "$msg" ]]; then
		case "$nodata" in
		true) msg="no data in the response" ;;
		unreadable) msg="the response could not be read" ;;
		esac
	fi
	printf '%s\n' "${msg:-gh exited with status $3}"
}

# Prints the review worktree that the PR's pr.json names, or nothing when it names none or there is no pr.json. Read
# without the PR's lock: a run may be changing it.
status_worktree() { # <host> <owner> <repo> <N>
	local key dir
	key=$(host_key "$1") && dir=$(pr_state_dir "$key" "$2" "$3" "$4" 2>/dev/null) && [[ -f "$dir/pr.json" ]] || return 0
	jq -r '.worktree | strings' "$dir/pr.json" 2>/dev/null || true
}

# The environment variables gh takes a token from, as gh auth status --json hosts names them in an account's
# tokenSource. Any other tokenSource (keyring, oauth_token) is a token gh stores for the login.
STATUS_ENV_TOKENS=" GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN "

# Prints the account's credential on two lines, its source then its token, or fails (1) when it has none. <host> is
# host_key's name, <source> where gh auth status found the login's token: one of STATUS_ENV_TOKENS gives that
# variable's token, which gh auth status found for <login> on <host> (it is used on that host only); any other, or none
# (-u, the config's list), the token gh stores for <login> on <host> (gh auth token, source "stored"), only: a login
# that -u or the config's list names is never looked up in gh auth status, which checks every host it knows. API calls:
# none.
status_credential() { # <host> <login> <source>
	local src=${3:-stored} token
	case "$STATUS_ENV_TOKENS" in
	*" $src "*) token=${!src:-} ;;
	*)
		src=stored
		token=$(gh auth token --hostname "$1" --user "$2" 2>/dev/null) || return 1
		;;
	esac
	[[ -n "$token" ]] || return 1
	printf '%s\n%s\n' "$src" "$token"
}

# Stops the processes <pid>..., children of this shell: SIGTERM to each, then waits for each, by its PID: in a trap,
# Bash 5.3's wait without one can loop forever on a child it has already reaped.
status_stop() { # <pid>...
	local p
	for p in "$@"; do
		kill -TERM "$p" 2>/dev/null || true
	done
	for p in "$@"; do
		wait "$p" 2>/dev/null || true
	done
}

# Runs <command> in the background and waits for it, its PID in STATUS_CALL meanwhile: a SIGTERM to the account's worker
# (status_account) stops it then, where it would wait for a command in the foreground to end. Its stdin is the caller's.
# Its status.
status_call() { # <command> [<arg>...]
	local rc=0
	"$@" <&0 &
	STATUS_CALL=$!
	wait "$STATUS_CALL" || rc=$?
	STATUS_CALL=""
	return "$rc"
}

# Prints one account's data as one JSON object, which status_parts makes its part of the status: {host (as given),
# keyhost (host_key's), me, source (where its token came from, status_credential's, or "ambient" for the active
# account), failure (its error, or ""), roles ([{id, role}]: the open PRs that <user> authored, was asked to review
# (directly, not through a team) or reviewed on <host>), prs (each {node, reviews, records, worktree, fetched_at: when
# it was read, null for a PR read with an error on it, which is not reused, local_round: the last round posted from here
# before it was read, status_local_rounds')}. A step that fails is the account's error, and what could be read is still
# printed. A PR whose entry in <cache> (a file: the content of a status_cache_state ok, or nothing: none) has the
# updatedAt the search gives, was read less than STATUS_CACHE_MAX_AGE ago, and after the last round posted from here, is
# not read again: its entry is kept, with the checks the search gives and its worktree read again; the records of one
# read again are kept when its reviews are the same. Runs as a background job, a process of its own (status_read): the
# account's token stays in it, and every call it makes is to <host>. Its searches run at the same time, the rest one
# call after the other. Its files are in <folder>, which the caller removes. A SIGTERM stops it: the gh calls it waits
# for (STATUS_CALL), the searches too, then it exits 143; a call made in a command substitution (the login, the token,
# more than 100 reviews) ends first. API calls: one for the login (none with <user>), one per role and 100 PRs found,
# and, for the PRs read again, one per STATUS_BATCH PRs, one per PR with more than 100 reviews, and one per 100 older
# comments a PR's answer needs (STATUS_OLDER).
# A function with a { } body: a background job that runs one with a ( ) body is two processes, and its PID is the one
# without the trap.
status_account() { # <host> <user, empty: the active account> <token source, from gh auth status> <folder> <cache>
	local given=$1 me=$2 source=$3 tmp=$4 cache=$5 host cred token role q rc failure count batch entry info h o r n
	local more cached reviews records worktree pr cursor merged read=false i roles qs searches=()
	STATUS_ERROR="" STATUS_CALL="" STATUS_SEARCHES=""
	trap 'trap "" TERM; status_stop $STATUS_CALL $STATUS_SEARCHES; exit 143' TERM
	# The host as gh takes it: lowercase, without https's default port (gh refuses GHE.example.com:443). host_key's
	# name, which is also the host in each PR's key. The account's entry keeps the host as given.
	host=$(host_key "$given") || host=$given
	# Nothing on stdin: no call of the account's reads it.
	exec </dev/null
	: >"$tmp/roles.jsonl"
	: >"$tmp/cached.jsonl"
	: >"$tmp/nodes.jsonl"
	: >"$tmp/prs.jsonl"
	# The rounds posted from here, read before any PR is: a round posted after this is in a later run's.
	status_local_rounds "$host" >"$tmp/local.json" 2>/dev/null && [[ -s "$tmp/local.json" ]] ||
		echo '{}' >"$tmp/local.json"
	if [[ -n "$me" ]]; then
		if cred=$(status_credential "$host" "$me" "$source"); then
			source=${cred%%$'\n'*}
			token=${cred#*$'\n'}
			export GH_TOKEN="$token" GH_ENTERPRISE_TOKEN="$token"
		else
			failure="no stored gh login for '$me' on $host (gh auth login); a login that only an environment token"
			status_error "$failure gives is read when status runs without -u or a config accounts list"
		fi
	else
		source=ambient
		me=$(operator_login "$host") || STATUS_ERROR="could not read the account's login on $host"
	fi
	if [[ -z "$STATUS_ERROR" ]]; then
		roles=(author reviewer reviewed)
		# Requests made to <user> directly: review-requested: also matches those made to a team they are in.
		qs=("author:$me" "user-review-requested:$me" "reviewed-by:$me")
		# The three searches at the same time, each to its own files, then read in the roles' order: the same result,
		# and the same errors in the same order, as one after the other. GitHub's secondary rate limits are about many
		# concurrent requests (at most 100); a run makes at most 3 per account, STATUS_JOBS accounts at once. Each is gh
		# itself in the background, its PID in STATUS_SEARCHES while they run (status_account's trap).
		for i in 0 1 2; do
			gh api graphql --hostname "$host" --paginate -f query="$STATUS_SEARCH_QUERY" \
				-f q="is:pr is:open archived:false ${qs[i]}" >"$tmp/search$i.out" 2>"$tmp/search$i.err" &
			searches[i]=$!
			STATUS_SEARCHES="$STATUS_SEARCHES $!"
		done
		for i in 0 1 2; do
			rc=0
			wait "${searches[i]}" || rc=$?
			echo "$rc" >"$tmp/search$i.rc"
		done
		STATUS_SEARCHES=""
		for i in 0 1 2; do
			role=${roles[i]} q=${qs[i]}
			rc=$(cat "$tmp/search$i.rc")
			# What the pages that came back found counts, even when gh failed on a later page or with GraphQL errors.
			jq -c -s --arg role "$role" '.[] | .data?.search?.nodes? // [] | .[] | select(.id? != null)
				| {id, role: $role, updatedAt, commits}' "$tmp/search$i.out" >>"$tmp/roles.jsonl" 2>/dev/null || true
			if failure=$(status_gh_failure "$tmp/search$i.out" "$tmp/search$i.err" "$rc"); then
				status_error "could not search the PRs of $me on $host ($q): $failure"
			fi
			count=$(jq -s 'map(.data?.search?.issueCount? | numbers) | max // 0' "$tmp/search$i.out" 2>/dev/null) ||
				count=0
			if [[ "$count" -gt "$STATUS_SEARCH_MAX" ]]; then
				failure="$q matches $count open PRs, and a search reads the first $STATUS_SEARCH_MAX"
				status_error "too many PRs to list for the $role role on $host: $failure"
			fi
		done
		# The cache's entries of this account's PRs: the same host and login, read from the run's one copy of it.
		if ! jq -c --arg h "$host" --arg me "$me" '.accounts[] | select(.keyhost == $h and .me == $me) | .prs[]' \
			"$cache" >"$tmp/cached.jsonl" 2>/dev/null; then
			status_cache_ignored "$me" "$host"
			: >"$tmp/cached.jsonl"
		fi
	fi
	# Each PR found: its cache entry when it still holds, with the search's checks, else {node: null} to read it. An entry
	# read before the last round posted from here (local_round, status_local_rounds) does not hold: the search can give the
	# updatedAt from before that round for a minute or more. A PR that more than one search found is read again when they
	# saw different updatedAt (it changed between them), or different checks (its last commit, or their state): checks
	# change without moving updatedAt, and the searches run at once, so none of them is known to be the latest. Else its
	# checks are the ones they saw. When the cache's entries can't be matched to the PRs found, none is used: a warning,
	# and every PR is read.
	# shellcheck disable=SC2016 # $c etc. are jq variables
	if ! jq -c -s -L "${LIB_DIR:?}" --slurpfile c "$tmp/cached.jsonl" --slurpfile l "$tmp/local.json" \
		--argjson age "$STATUS_CACHE_MAX_AGE" 'include "status";
		(now - $age) as $since | (reduce $c[] as $e ({}; .[$e.node.id] = $e)) as $cached
		| group_by(.id)[] | . as $seen | .[0] as $s | [$seen[].commits | select(. != null)] as $checks | $cached[$s.id]
		| if . != null and all($seen[]; .updatedAt == $s.updatedAt) and .node.updatedAt == $s.updatedAt
			and ($checks | unique | length) <= 1 and (.fetched_at // 0) > $since
			and (.local_round // 0) >= ($l[0][.node | status_local_key] // 0)
		then .node.commits = ($checks[0] // .node.commits)
		else {id: $s.id, node: null} end' "$tmp/roles.jsonl" \
		>"$tmp/found.jsonl" 2>/dev/null; then
		status_cache_ignored "$me" "$host"
		: >"$tmp/cached.jsonl"
		jq -c -s 'group_by(.id)[] | {id: .[0].id, node: null}' "$tmp/roles.jsonl" >"$tmp/found.jsonl" || {
			: >"$tmp/found.jsonl"
			status_error "could not read the PRs found on $host"
		}
	fi
	jq -c 'select(.node != null)' "$tmp/found.jsonl" >"$tmp/nodes.jsonl"
	while IFS= read -r batch; do
		[[ -n "$batch" ]] || continue
		read=true rc=0
		{
			jq -cn --arg q "$STATUS_PR_QUERY" --argjson ids "$batch" '{query: $q, variables: {ids: $ids}}' >"$tmp/query" &&
				status_call gh api graphql --hostname "$host" --input - <"$tmp/query"
		} >"$tmp/out" 2>"$tmp/err" || rc=$?
		# A PR gone since the search, or one the token can't read, is a null node with an error: the other nodes still
		# count, and the error makes the account incomplete. One merged or closed since the search is left out. A node
		# with an error on its path (a field GitHub could not give, now null) is partial: listed, but not reused by the
		# next run (no fetched_at). An error whose path names no node, or gh failing without errors, makes every node of
		# the query partial.
		# shellcheck disable=SC2016 # $e etc. are jq variables
		jq -c --argjson rc "$rc" 'def at: if type == "array" and length >= 2 and .[0] == "nodes"
				and (.[1] | type == "number") then .[1] else null end;
			[.errors[]? | .path? | at] as $e
			| .data?.nodes? // [] | to_entries[] | .key as $i | .value | select(. != null and .state == "OPEN")
			| {node: ., partial: (($rc != 0 and $e == []) or any($e[]; . == null or . == $i))}' "$tmp/out" \
			>>"$tmp/nodes.jsonl" 2>/dev/null || true
		if failure=$(status_gh_failure "$tmp/out" "$tmp/err" "$rc"); then
			status_error "could not read the data of $(jq -r length <<<"$batch") PRs on $host: $failure"
		fi
	done < <(jq -c -s --argjson n "$STATUS_BATCH" 'map(select(.node == null) | .id)
		| range(0; length; $n) as $i | .[$i:$i + $n]' "$tmp/found.jsonl")
	# The PRs read again are joined to their cache entries by ID, in one pass over the cache: each gets the entry's
	# reviews and records as prev (below, its records stand while its reviews are the same). When that pass fails, the
	# records are worked out again.
	# shellcheck disable=SC2016 # $c etc. are jq variables
	if [[ "$read" == true && -s "$tmp/cached.jsonl" ]] && jq -n -c --slurpfile c "$tmp/cached.jsonl" '
		(reduce $c[] as $e ({}; .[$e.node.id] = {reviews: $e.reviews, records: $e.records})) as $prev
		| inputs | if has("records") then . else .prev = $prev[.node.id] end' "$tmp/nodes.jsonl" \
		>"$tmp/joined.jsonl" 2>/dev/null; then
		mv "$tmp/joined.jsonl" "$tmp/nodes.jsonl"
	fi
	while IFS= read -r entry <&3; do
		info=$(jq -r 'has("records") as $c | .node | [(.url | sub("^https?://"; "") | split("/") | .[0, 1, 2]),
			.number, (.reviews.totalCount > (.reviews.nodes | length)), $c] | @tsv' <<<"$entry") || continue
		IFS=$'\t' read -r h o r n more cached <<<"$info"
		worktree=$(status_worktree "$h" "$o" "$r" "$n")
		# A cache entry that holds: its worktree may have changed, as pr.json says, and its checks may need older
		# comments (STATUS_OLDER, below).
		if [[ "$cached" == true ]]; then
			pr=$(jq -c --arg wt "$worktree" '.worktree = (if $wt == "" then null else $wt end)' <<<"$entry") || {
				status_error "could not read the data of $o/$r#$n"
				continue
			}
		else
			# Records are a function of the reviews (round_records): the cache's (prev) stand while they are the same.
			# Its reviews and those records, on two lines (one when they don't stand), in one call when the PR's first
			# 100 reviews are all of them.
			if [[ "$more" == true ]]; then
				reviews=$(fetch_reviews "$h" "$o" "$r" "$n") || {
					status_error "could not read the reviews of $o/$r#$n"
					continue
				}
				printf '%s\n' "$reviews" >"$tmp/reviews"
				records=$(jq -c --slurpfile rv "$tmp/reviews" '.prev | select(. != null and .reviews == $rv[0])
					| .records' <<<"$entry" 2>/dev/null) || records=""
			else
				# shellcheck disable=SC2016 # $r is a jq variable
				reviews=$(jq -c -L "${LIB_DIR:?}" 'include "status"; [.node.reviews.nodes[] | status_review] as $r
					| $r, (.prev | select(. != null and .reviews == $r) | .records)' <<<"$entry") || {
					status_error "could not read the reviews of $o/$r#$n"
					continue
				}
				records=""
				[[ "$reviews" != *$'\n'* ]] || records=${reviews#*$'\n'}
				reviews=${reviews%%$'\n'*}
			fi
			[[ -n "$records" ]] || records=$(round_records "$h" "$o" "$r" "$n" "$me" <<<"$reviews") || {
				status_error "could not read the rounds of $o/$r#$n"
				continue
			}
			pr=$(printf '%s\n%s\n%s\n' "$entry" "$reviews" "$records" |
				jq -c -s -L "${LIB_DIR:?}" --arg wt "$worktree" --slurpfile l "$tmp/local.json" 'include "status";
					{node: .[0].node, reviews: .[1], records: .[2],
					worktree: (if $wt == "" then null else $wt end),
					fetched_at: (if .[0].partial then null else now | floor end),
					local_round: ($l[0][.[0].node | status_local_key] // 0)}') || {
				status_error "could not read the data of $o/$r#$n"
				continue
			}
		fi
		# The comments before the last 100, a page at a time, while the PR's answer needs them (STATUS_OLDER). A page
		# that fails is the account's error, and the PR is listed with the comments read so far.
		while cursor=$(jq -r -L "${LIB_DIR:?}" --arg me "$me" "$STATUS_OLDER" <<<"$pr") && [[ -n "$cursor" ]]; do
			rc=0
			{
				jq -cn --arg q "$STATUS_COMMENTS_QUERY" --arg id "$(jq -r .node.id <<<"$pr")" --arg before "$cursor" \
					'{query: $q, variables: {id: $id, before: $before}}' >"$tmp/query" &&
					status_call gh api graphql --hostname "$host" --input - <"$tmp/query"
			} >"$tmp/out" 2>"$tmp/err" || rc=$?
			if failure=$(status_gh_failure "$tmp/out" "$tmp/err" "$rc"); then
				status_error "could not read the older comments of $o/$r#$n: $failure"
				break
			fi
			# shellcheck disable=SC2016 # $p and $c are jq variables
			if ! merged=$(jq -c -s '.[0] as $p | .[1].data.node.comments as $c | select($c.nodes | type == "array")
				| $p | .node.comments = {pageInfo: $c.pageInfo, nodes: ($c.nodes + .node.comments.nodes)}' \
				- "$tmp/out" <<<"$pr") || [[ -z "$merged" ]]; then
				status_error "could not read the older comments of $o/$r#$n: no comments in the response"
				break
			fi
			pr=$merged
		done
		printf '%s\n' "$pr" >>"$tmp/prs.jsonl"
	done 3<"$tmp/nodes.jsonl"
	jq -n -c --slurpfile prs "$tmp/prs.jsonl" --slurpfile roles "$tmp/roles.jsonl" --arg host "$given" \
		--arg keyhost "$host" --arg me "$me" --arg source "$source" --arg failure "$STATUS_ERROR" \
		'{host: $host, keyhost: $keyhost, me: $me, source: $source, failure: $failure,
			roles: [$roles[] | {id, role}], prs: $prs}'
}

# Stops status_read on <signal>, in its subshell: its workers (STATUS_WORKERS), waited for, then its folder, then the
# subshell itself, by the same signal.
status_read_stop() { # <signal: INT or TERM>
	trap '' INT TERM
	# shellcheck disable=SC2086 # PIDs, one per word, maybe none
	status_stop $STATUS_WORKERS
	rm -rf "$dir"
	trap - "$1" EXIT
	kill "-$1" "$STATUS_SELF"
}

# Prints each account's data (status_account's), one per line, in the order of <accounts> (status_accounts'), from the
# cache on stdin, read once into one file that each account reads (status_account's <cache>). The accounts are read at
# the same time, STATUS_JOBS at once, each a background job with its own token, its data, its stderr and its files in a
# private temporary folder (in TMPDIR, removed when the run ends): then each account's stderr, whole, and its data, in
# the accounts' order, as one account after the other prints them. An account that prints nothing is one that could
# not be read. API calls: status_account's.
#
# Interrupted, by SIGINT (^C) or SIGTERM (the dashboard's stop, to the run's process group), it stops its workers and
# waits for them, then removes the folder, and dies of the same signal; cmd_status waits for it, then dies of it too
# (130 or 143). ^C does not reach a background job (without job control, it ignores SIGINT), so each worker running is
# sent a SIGTERM (STATUS_WORKERS), which its trap passes on to its gh calls (status_account). The workers stay in the
# run's process group, so that the dashboard's SIGKILL after its SIGTERM still reaches them all.
status_read() ( # <accounts> < <cache>
	local i=0 n=0 h u src raw
	# Not local: on a signal, Bash 3.2 runs the traps without the function's locals. The subshell keeps them.
	dir=$(mktemp -d "${TMPDIR:-/tmp}/gh-pr-review-status.XXXXXX") || exit 1
	STATUS_WORKERS=""
	# This subshell's PID, which $$ is not (Bash 3.2 has no BASHPID): the parent of a process it runs.
	STATUS_SELF=$(exec sh -c 'echo "$PPID"')
	trap 'rm -rf "$dir"' EXIT
	trap 'status_read_stop INT' INT
	trap 'status_read_stop TERM' TERM
	cat >"$dir/cache"
	while IFS=$'\t' read -r h u src; do
		mkdir "$dir/$i" || exit 1
		status_account "$h" "$u" "$src" "$dir/$i" "$dir/cache" >"$dir/$i.out" 2>"$dir/$i.err" &
		STATUS_WORKERS="$STATUS_WORKERS $!"
		i=$((i + 1))
		[[ $((i % STATUS_JOBS)) != 0 ]] || {
			wait
			STATUS_WORKERS=""
		}
	done <<<"$1"
	wait
	STATUS_WORKERS=""
	while IFS=$'\t' read -r h u src; do
		cat "$dir/$n.err" >&2
		raw=$(cat "$dir/$n.out")
		[[ -n "$raw" ]] || raw=$(jq -n -c --arg h "$h" --arg u "$u" '{host: $h, keyhost: $h, me: $u, source: null,
			failure: "the account could not be read", roles: [], prs: []}')
		printf '%s\n' "$raw"
		n=$((n + 1))
	done <<<"$1"
)

# Warns that the cache's data of an account is not used: every PR it found is read.
status_cache_ignored() { # <login> <host>
	echo "Warning: ignoring the status cache's data of $1 on $2, which could not be read: $(status_cache_file)" >&2
}

# Prints each account's part of the status, one per line: {account, keyhost, open, prs} (status_account in
# lib/status.jq) and its source, from the account's data on stdin, one per line (status_account's). Its PRs' hidden
# state (stale: never a PR <held> names, status_org's held) and loop check are told now, from <stale-days>. API calls:
# none.
status_parts() { # <stale-days> [<held: JSON>]
	# Each PR's loop check, as rounds gives it: a review or comment since the last round lifts a stop (lifted_since).
	# shellcheck disable=SC2016 # $a etc. are jq variables
	# The held map comes in a file: a held lane of many PRs would pass the length of one argument.
	jq -c -L "${LIB_DIR:?}" --argjson days "$1" --slurpfile helds <(printf '%s\n' "${2:-"{}"}") '
		include "loop"; include "records"; include "status";
		$helds[0] as $held
		| . as $a
		| [$a.prs[] | . as $p | status_author as $login
			| .loop = ($p.records | loop_decide({}; $p.node | status_size; $p.node.headRefOid; $p.records != [] and
				($p | status_reviews + status_comments + status_thread_comments
					| any(.[]; lifts_stop($p.records[-1].posted_at // ""; $login)))))]
		| status_account(.; $a.roles; $a.host; $a.keyhost; $a.me; $a.failure; $days; $held) + {source: $a.source}'
}

# Prints the accounts status reads, one per line, <host> TAB <login> TAB <token source>: <login from -u> on GH_HOST's
# host (github.com by default); else the config's accounts list, in its order, each host github.com by default; else
# every login that `gh auth status --json hosts` lists, on every host, in its order, with its tokenSource (where gh
# found its token: status_credential), a login it lists twice on a host (from the environment and stored) once, the
# first; else (it lists none, or this gh has no --json) the active account on GH_HOST's host, an empty login. -u and
# the config's list say no token source (status_credential: the stored token only). Empty fields are last: read splits
# on tabs.
status_accounts() { # <login from -u>
	local list
	if [[ -n "$1" ]]; then
		printf '%s\t%s\t\n' "${GH_HOST:-github.com}" "$1"
		return 0
	fi
	list=$(config_get .accounts "") || return 1
	if [[ -n "$list" ]] && ! list=$(jq -r 'if type == "array" and all(.[]; type == "object"
		and (.user | type == "string" and . != "") and (.host | . == null or type == "string"))
		then .[] | [(.host // "" | if . == "" then "github.com" else . end), .user, ""] | @tsv
		else error("accounts") end' \
		<<<"$list" 2>/dev/null); then
		echo "Error: the config's accounts must be a list of {\"host\": <host>, \"user\": <login>}: $(config_file)" >&2
		return 1
	fi
	[[ -n "$list" ]] || list=$(gh auth status --json hosts 2>/dev/null | jq -r '[.hosts | to_entries[] | .key as $h
		| .value[]? | [.host // $h, .login, (.tokenSource | strings // "")]
		| select(.[1] | type == "string" and . != "")]
		| reduce .[] as $a ({seen: {}, out: []};
			(($a[0] | ascii_downcase | sub(":443$"; "")) + " " + ($a[1] | ascii_downcase)) as $k
			| if .seen[$k] then . else .seen[$k] = true | .out += [$a] end)
		| .out[] | @tsv' 2>/dev/null) || list=""
	[[ -n "$list" ]] || list="${GH_HOST:-github.com}"$'\t\t'
	printf '%s\n' "$list"
}

# Prints why gc_candidates can't be told, as a warning.
status_gc_warn() { # <why>
	echo "Warning: could not count the review worktrees of merged or closed PRs: $1" >&2
}

# Prints the accounts that may ask <host> (host_key's name) the states of PRs, one per line, <login> TAB <source>, in
# the accounts' order: those of this run that read it (ok), with where their token came from (status_account).
status_gc_accounts() { # <parts> <host>
	jq -r --arg h "$2" 'select(.account.ok and .keyhost == $h and (.account.user | type == "string"))
		| [.account.user, .source // "stored"] | @tsv' <<<"$1"
}

# Prints how many review worktrees of merged or closed PRs gc looks at, or null when it can't tell: the PR folders in
# the state folder whose pr.json names a review worktree that is there, and whose PR is merged or closed. Which of them
# gc removes is gc's to decide (a dirty worktree, a held lock). A PR an account read as open (the open list of each of
# <parts>) is not asked about. The others are asked in one GraphQL query per host, with the credential of the host's
# first account of this run that read it (status_gc_accounts), never another; the ones it can't read (an error on their
# alias: NOT_FOUND, FORBIDDEN, a private repo of another account) are asked again with the next account, and the ones
# read stand. No state folder: 0. A host without such an account, or with a port, a state folder that is there but can't
# be searched, a pr.json that can't be read or is not one JSON object (named), a query that fails as a whole, or a PR
# that no account can read (named: whether it is merged or closed is unknown), is a warning, and null; the accounts stay
# ok. API calls: per host with PRs to ask, one query per account until all are read, and one gh auth token per stored
# account asked. Read-only: no lock.
status_gc() { # <parts: one account part per line>
	local parts=$1 root real found f rel h o r n wt open cands hosts host user src cred pending query rc result
	local token tmp count=0
	root=$(state_root)
	if path_absent "$root"; then
		echo 0
		return 0
	fi
	tmp=$(mktemp -d) || {
		echo null
		return 0
	}
	# The folder itself, whatever the spelling (a link to it, a trailing slash): the PR folders are named from it. Links
	# below it are followed, as gc follows them (gc_walk).
	if ! real=$(cd -P -- "$root" 2>/dev/null && pwd -P) ||
		! found=$(cd -- "$real" && find -L . -mindepth 5 -maxdepth 5 -name pr.json 2>/dev/null); then
		status_gc_warn "$root could not be searched"
		rm -rf "$tmp"
		echo null
		return 0
	fi
	open=$(jq -s -c 'map(.open[]?)' <<<"$parts")
	: >"$tmp/cands"
	# A pr.json read, as gc reads it (one JSON object), names a worktree or none; one that can't be read or isn't one
	# object leaves its PR unknown: it is named, and the count can't be told.
	while IFS= read -r f; do
		rel=${f#./}
		rel=${rel%/pr.json}
		IFS=/ read -r h o r n <<<"$rel"
		[[ "$(pr_key "$h" "$o" "$r" "$n" 2>/dev/null)" == "$rel" && -f "$real/$rel/pr.json" ]] || continue
		if ! wt=$(jq -r -s 'if length == 1 and (.[0] | type) == "object" then .[0].worktree | strings
			else error("not one JSON object") end' "$real/$rel/pr.json" 2>/dev/null); then
			status_gc_warn "${root%/}/$rel/pr.json could not be read, or is not one JSON object"
			count=null
		elif [[ -n "$wt" && -d "$wt" ]]; then
			printf '%s\n' "$rel" >>"$tmp/cands"
		fi
	done <<<"$found"
	if [[ "$count" == null ]]; then
		rm -rf "$tmp"
		echo null
		return 0
	fi
	cands=$(jq -R -s -c --argjson open "$open" 'split("\n") - [""] - $open | sort' "$tmp/cands")
	hosts=$(jq -r 'map(split("/")[0]) | unique[]' <<<"$cands")
	# A host is asked only with the accounts of this run that read it, each with its own credential: one without such
	# an account, or one gh can't address (a port other than https's: gh refuses it, and the host without it may be
	# another service), is not asked at all, and its PRs can't be counted. Then no host is asked: the count is null.
	for host in $hosts; do
		if [[ "$host" == *:* ]]; then
			status_gc_warn "gh can't address $host (its port), so its PRs are not asked about"
			count=null
		elif [[ -z "$(status_gc_accounts "$parts" "$host")" ]]; then
			status_gc_warn "no account of this run read $host, so its PRs are not asked about"
			count=null
		fi
	done
	if [[ "$count" == null ]]; then
		rm -rf "$tmp"
		echo null
		return 0
	fi
	for host in $hosts; do
		pending=$(jq -c --arg h "$host" 'map(select(split("/")[0] == $h))' <<<"$cands")
		while IFS=$'\t' read -r user src; do
			# The names are a PR key's (pr_key): letters, digits, ".", "_" and "-", safe in a GraphQL string.
			query=$(jq -r 'to_entries | map(.key as $i | .value | split("/") as [$h, $o, $r, $n]
				| "p\($i): repository(owner: \"\($o)\", name: \"\($r)\") { pullRequest(number: \($n)) { state } }")
				| "query { \(join(" ")) }"' <<<"$pending")
			rc=0
			# The account's token for this call only, from where the account's came from (status_credential); none for
			# the active account (ambient): gh's own login on the host, the one it read the host with.
			token=""
			if [[ "$src" != ambient ]]; then
				if cred=$(status_credential "$host" "$user" "$src"); then
					token=${cred#*$'\n'}
				else
					echo "no gh login for '$user' on $host" >"$tmp/err"
					: >"$tmp/out"
					rc=1
				fi
			fi
			if [[ "$rc" != 0 ]]; then
				:
			elif [[ -n "$token" ]]; then
				jq -n -c --arg q "$query" '{query: $q}' | GH_TOKEN=$token GH_ENTERPRISE_TOKEN=$token \
					gh api graphql --hostname "$host" --input - >"$tmp/out" 2>"$tmp/err" || rc=$?
			else
				jq -n -c --arg q "$query" '{query: $q}' |
					gh api graphql --hostname "$host" --input - >"$tmp/out" 2>"$tmp/err" || rc=$?
			fi
			# An error whose path starts at a PR's alias (NOT_FOUND, FORBIDDEN: a repository the account can't see)
			# leaves that PR to the next account; the PRs read stand. Any other error (no path: a rate limit, …), a
			# response without data, or a gh failure without such errors, is the whole query's: null.
			# shellcheck disable=SC2016 # $r, $p, $n and $a are jq variables
			if ! result=$(jq -c -s --argjson p "$pending" --argjson rc "$rc" '
				def alias($n): if type == "array" and length > 0 and (.[0] | type == "string" and test("^p[0-9]+$"))
					and (.[0][1:] | tonumber) < $n then .[0] else null end;
				.[0] as $r | ($p | length) as $n
				| select(($r | type) == "object" and ($r.data | type) == "object")
				| [$r.errors[]? | .path | alias($n)] as $erred
				| select(all($r.errors[]?; .path | alias($n) != null) and ($rc == 0 or $erred != []))
				| [$p | to_entries[] | "p\(.key)" as $a | {key: .value,
					state: (if any($erred[]; . == $a) then null else $r.data[$a].pullRequest.state? end)}]
				| {n: map(select(.state == "MERGED" or .state == "CLOSED")) | length,
					left: map(select(.state | type != "string") | .key)}' "$tmp/out" 2>/dev/null) ||
				[[ -z "$result" ]]; then
				status_gc_warn "the states of PRs on $host: $(status_gh_failure "$tmp/out" "$tmp/err" "$rc" ||
					echo "no data in the response")"
				count=null
				break 2
			fi
			count=$((count + $(jq .n <<<"$result")))
			pending=$(jq -c .left <<<"$result")
			[[ "$pending" != "[]" ]] || break
		done < <(status_gc_accounts "$parts" "$host")
		# A PR that no account of this run can read may be merged or closed: the count can't be told. Leaving it out
		# would print a count that may be short.
		if [[ "$pending" != "[]" ]]; then
			status_gc_warn "no account of this run can read the state of $(jq -r 'map(sub("/(?<n>[0-9]+)$"; "#\(.n)"))
				| join(", ")' <<<"$pending")"
			count=null
			break
		fi
	done
	rm -rf "$tmp"
	echo "$count"
}

# Prints the file status keeps its last result in: <state root>/status-cache.json. Its first line holds the line
# --short prints (status_cache_save).
status_cache_file() {
	echo "$(state_root)/status-cache.json"
}

# Prints what makes the cache's data of a PR: the code that reads it (lib/). A cache from other code is not reused.
status_cache_tool() {
	cat "${LIB_DIR:?}"/*.sh "$LIB_DIR"/*.jq | cksum
}

# Prints what the cache on stdin, the content of the file, is: ok (this schema, from this code), tool (this schema, from
# other code: not reused, not printed by --cached), schema (another schema) or corrupt (not JSON, or not a cache: an
# account or a PR entry of another shape than status_cache_save writes).
# shellcheck disable=SC2016 # $s and $tool are jq variables
status_cache_state() {
	jq -r -s --argjson s "$STATUS_CACHE_SCHEMA" --arg tool "$(status_cache_tool)" '
		def str: type == "string";
		def entry: type == "object"
			and (.node | type == "object" and (.id | str) and (.updatedAt | str) and (.url | str)
				and (.number | type == "number"))
			and (.reviews | type == "array") and (.records | type == "array")
			and (.fetched_at | type == "number" or . == null) and (.worktree | . == null or str)
			and (.local_round | . == null or type == "number");
		def account: type == "object" and (.host | str) and (.keyhost | str) and (.me | str) and (.failure | str)
			and (.source | . == null or str)
			and (.roles | type == "array" and all(.[]; type == "object" and (.id | str) and (.role | str)))
			and (.prs | type == "array" and all(.[]; entry));
		if length != 1 or (.[0] | type) != "object" or (.[0].schema | type) != "number" then "corrupt"
		else .[0] | if .schema != $s then "schema"
		elif (.accounts | type) != "array" or (.generated_at | str | not) or (all(.accounts[]; account) | not)
			or (.gc_candidates | . != null and type != "number") or (.short | str | not) then "corrupt"
		elif .tool != $tool then "tool" else "ok" end end' 2>/dev/null || echo corrupt
}

# Writes <content> to <file>, readable by this user only (0600): to a temporary file next to it (.<name>.XXXXXX, a
# name that is the tool's), moved in once complete, so a reader sees the last file or the new one, whole. The folder is
# made (0700) when missing. A <file> that is there and is not a file (a folder, which mv would move it into) is not
# replaced. Fails (1) when it can't write, and leaves no temporary file.
status_write() { # <file> <content>
	local tmp=""
	if ! (umask 077 && mkdir -p "${1%/*}") 2>/dev/null || ! tmp=$(mktemp "${1%/*}/.${1##*/}.XXXXXX" 2>/dev/null) ||
		! printf '%s\n' "$2" >"$tmp" || [[ -e "$1" && ! -f "$1" ]] || ! mv -f "$tmp" "$1" 2>/dev/null; then
		[[ -z "$tmp" ]] || rm -f "$tmp"
		return 1
	fi
}

# Writes the run's result to the cache (status_cache_file), one file renamed into place, so a reader sees one run's
# result whole: {short, schema, tool, generated_at, gc_candidates, accounts (each account's data, status_account's)}.
# short is the line --short prints: ⚑ the PRs whose next move is mine now (merging aside), ✓ my PRs to merge,
# none on hold, of the PRs status lists without options (the default stale days too: the parts are worked out again
# when the run's <stale-days> differ); ✗ when an account failed. It is the first key, alone on the file's first line,
# which --short reads without the rest (status_short). No token is in the cache: an account's source names where its
# token came from. A failure is a warning only.
status_cache_save() { # <accounts' data, one per line> <parts, one per line> <gc> <generated_at> <ignore> <stale-days>
	# <org: status_org's>
	local file json short parts=$2 held
	file=$(status_cache_file)
	held=$(jq -c .held <<<"$7") || held='{}'
	# shellcheck disable=SC2016 # $gc etc. are jq variables
	if ! { [[ "$6" == "$STATUS_STALE_DAYS" ]] || parts=$(status_parts "$STATUS_STALE_DAYS" "$held" <<<"$1"); } ||
		! short=$(jq -r -s -L "${LIB_DIR:?}" --argjson gc "$3" --argjson ignore "$5" --slurpfile orgs <(printf '%s\n' "$7") \
			'include "status"; $orgs[0] as $org | status_merge($gc; {all: false, ignore: $ignore, role: null, org: $org})
		| (.prs | map(select(.hold == null))) as $prs
		| [($prs | map(select(.next.stage == "now" and .next.action != "merge")) | length | select(. > 0) | "⚑\(.)"),
			($prs | map(select(.next.action == "merge")) | length | select(. > 0) | "✓\(.)"),
			(select(any(.accounts[]; .ok | not)) | "✗")] | join(" ")' <<<"$parts") ||
		! json=$(printf '%s' "$1" | jq -j -s --argjson schema "$STATUS_CACHE_SCHEMA" \
			--arg tool "$(status_cache_tool)" --arg at "$4" --argjson gc "$3" --arg short "$short" \
			'{schema: $schema, tool: $tool, generated_at: $at, gc_candidates: $gc, accounts: .}
			| "{\"short\":\($short | tojson),\n" + (tojson | .[1:])') ||
		! status_write "$file" "$json"; then
		echo "Warning: could not write the status cache: $file" >&2
	fi
}

# Prints the line of the last status run (status_cache_save), or nothing without one: the cache's first line, at most
# 256 characters of it, when it is {"short":"<line>", (a line without a quote or a backslash). Reads that line only:
# no gh call, no other library (the launcher runs it before it loads them), for a shell prompt or a status bar. A
# cache of another schema or from other code is a result all the same: its line is printed.
status_short() {
	local file line=""
	file=$(state_root)/status-cache.json
	[[ -f "$file" ]] || return 0
	IFS= read -r -n 256 line <"$file" || true
	[[ "$line" == '{"short":"'*'",' ]] || return 0
	line=${line#'{"short":"'}
	line=${line%'",'}
	[[ -z "$line" || "$line" == *[\"\\]* ]] || printf '%s\n' "$line"
}

# The status subcommand: the usage says its options.
cmd_status() {
	local as_json=false as_md=false all=false days=$STATUS_STALE_DAYS role=null user="${GH_PR_REVIEW_USER:-}"
	local given=false refresh=false cached=false
	local ignore accounts raws="" parts gc file state content="" reuse="" at="" status rc org
	local usage="Usage: gh pr-review status [--json | --md] [--all] [--stale-days <n>] [--mine | --reviewing]"
	usage+=" [-u <login>] [--refresh | --cached] | --short"
	if [[ $# -eq 1 && "$1" == --short ]]; then
		status_short
		return 0
	fi
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			as_json=true
			shift
			;;
		--md)
			as_md=true
			shift
			;;
		--all)
			all=true
			shift
			;;
		--refresh)
			refresh=true
			shift
			;;
		--cached)
			cached=true
			shift
			;;
		--mine | --reviewing)
			[[ "$role" == null ]] || {
				echo "Error: --mine and --reviewing can't be used together" >&2
				return 1
			}
			role='"author"'
			[[ "$1" == --mine ]] || role='"reviewer"'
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
			given=true
			shift 2
			;;
		-h | --help)
			echo "$usage"
			echo "The open PRs you authored, were asked to review or reviewed, with their rounds, loop label and"
			echo "next action, for each gh account: the config's accounts, else every login gh auth status"
			echo "lists; -u, one. --mine: only the PRs you authored; --reviewing: only those you are asked to"
			echo "review or reviewed. Bots, PRs without an update for --stale-days (default 30) and the config's"
			echo "ignore list are hidden, and counted on the last line; --all shows them."
			echo "A run keeps its result in the state folder (status-cache.json), and reads again only the PRs"
			echo "updated since. --refresh reads them all. --cached prints the last result, without a gh call."
			echo "--short prints one line from it, ⚑ your moves now and ✓ your PRs to merge, or nothing without one."
			echo "A PR that a newer one by its author restarts (the same title, or \"replaces #N\" in its description)"
			echo "is superseded. --json: the whole model; --md: the table in Markdown."
			return 0
			;;
		--short)
			echo "Error: --short takes no other option" >&2
			return 1
			;;
		*)
			echo "Unknown option for status: $1" >&2
			echo "$usage" >&2
			return 1
			;;
		esac
	done
	if [[ "$as_json" == true && "$as_md" == true ]]; then
		echo "Error: --json and --md can't be used together" >&2
		return 1
	fi
	if [[ "$cached" == true ]] && [[ "$refresh" == true || "$given" == true ]]; then
		echo "Error: --cached prints the last result, of the accounts it read: no --refresh or -u with it" >&2
		return 1
	fi
	ignore=$(config_get .ignore '[]') || return 1
	jq -e 'type == "array" and all(.[]; type == "string")' <<<"$ignore" >/dev/null 2>&1 || {
		echo "Error: the config's ignore must be a list of strings (owner/repo, owner/* or owner/repo#N, each with an" \
			"optional host/): $(config_file)" >&2
		return 1
	}
	# The holds and lanes: held PRs are never stale, and each PR gets its hold and lane (status_org). A PR that two lanes
	# list is in the first, with a warning.
	org=$(organize_config) && org=$(jq -c -L "${LIB_DIR:?}" 'include "status"; status_org' <<<"$org") || return 1
	jq -r '.twice[] | "Warning: \(.) is in more than one of the config'"'"'s lanes: it is in the first"' <<<"$org" >&2
	file=$(status_cache_file)
	# The cache is read once: all this run takes from it is one version, whatever another run writes meanwhile.
	state=none
	if [[ -e "$file" ]]; then
		content=$(cat -- "$file" 2>/dev/null) && state=$(status_cache_state <<<"$content") || state=corrupt
	fi
	if [[ "$cached" == true ]]; then
		# A cache from other code is refused as one of another schema: its records were made by that code, and this
		# code's rules over them would print a result neither would.
		case "$state" in
		ok) ;;
		none)
			echo "Error: no status result yet: $file (run gh pr-review status)" >&2
			return 1
			;;
		schema | tool)
			echo "Error: the status cache is from another version of gh-pr-review: $file (run gh pr-review status)" >&2
			return 1
			;;
		*)
			echo "Error: could not read the status cache: $file (run gh pr-review status)" >&2
			return 1
			;;
		esac
		if ! raws=$(jq -c '.accounts[]' <<<"$content") || ! gc=$(jq -c '.gc_candidates' <<<"$content") ||
			! at=$(jq -r '.generated_at' <<<"$content"); then
			echo "Error: could not read the status cache: $file" >&2
			return 1
		fi
	else
		case "$state" in
		corrupt) echo "Warning: ignoring the status cache, which could not be read: $file" >&2 ;;
		schema) echo "Warning: ignoring the status cache, which is of another format: $file" >&2 ;;
		tool) echo "Warning: ignoring the status cache, which other code (another gh-pr-review) wrote: $file" >&2 ;;
		esac
		[[ "$state" != ok || "$refresh" == true ]] || reuse=$content
		accounts=$(status_accounts "$user") || return 1
		# In the accounts' order: of two accounts whose turn on a PR ties, the first lists it. A SIGINT or SIGTERM
		# meanwhile (status_read stops its workers) is noted, not acted on, until status_read has ended: then this
		# shell dies of it. Without the trap, it would end at once, and the workers' end would come after the run's.
		STATUS_SIGNAL=""
		trap 'STATUS_SIGNAL=INT' INT
		trap 'STATUS_SIGNAL=TERM' TERM
		rc=0
		raws=$(status_read "$accounts" <<<"$reuse")$'\n' || rc=$?
		trap - INT TERM
		[[ -z "$STATUS_SIGNAL" ]] || kill "-$STATUS_SIGNAL" "$$"
		[[ "$rc" == 0 ]] || return 1
	fi
	parts=$(status_parts "$days" "$(jq -c .held <<<"$org")" <<<"$raws") || return 1
	[[ "$cached" == true ]] || gc=$(status_gc "$parts")
	status=$(jq -s -L "${LIB_DIR:?}" --argjson gc "$gc" --argjson all "$all" --argjson ignore "$ignore" \
		--argjson role "$role" --arg at "$at" --slurpfile orgs <(printf '%s\n' "$org") 'include "status";
		$orgs[0] as $org | status_merge($gc; {all: $all, ignore: $ignore, role: $role, org: $org})
		| if $at == "" then . else .generated_at = $at end' <<<"$parts") || return 1
	# Each PR's pending shepherd proposals (lib/shepherd.sh), read from the state folder at each run.
	status=$(jq --argjson s "$(shepherd_pending_counts)" \
		'.prs |= map(.shepherd_pending = ($s[.key | ascii_downcase] // 0))' <<<"$status") || return 1
	# STATUS_SAVE=false: a read for another command (the shepherd's), which never writes the cache.
	[[ "$cached" == true || "${STATUS_SAVE:-true}" == false ]] ||
		status_cache_save "$raws" "$parts" "$gc" "$(jq -r .generated_at <<<"$status")" "$ignore" "$days" "$org"
	if [[ "$as_json" == true ]]; then
		printf '%s\n' "$status"
	else
		# The table, or with --md the table in Markdown. With --cached, its last line, the one that counts hidden PRs
		# (it starts with a blank line: status_footer), says when it was made.
		jq -r -L "${LIB_DIR:?}" --argjson md "$as_md" --argjson cached "$cached" 'include "status";
			"cached, from \(.generated_at | fromdateiso8601 | strflocaltime("%Y-%m-%d %H:%M"))" as $at
			| [if $md then status_md else status_table end]
			| if $cached | not then .[]
			elif .[-1] | startswith("\n") then .[:-1][], .[-1] + " · " + $at else .[], "\n" + $at end' \
			<<<"$status"
	fi
	jq -e '.accounts != [] and all(.accounts[]; .ok)' <<<"$status" >/dev/null || return 1
}
