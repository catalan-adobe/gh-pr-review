#!/usr/bin/env bash
# The `gh pr-review status` subcommand: the open PRs that involve an account, with their rounds, loop label and whose
# turn it is. Read-only: no lock, clone or write. Functions only; the rules are in lib/status.jq.

# PRs per GraphQL query for their data.
STATUS_BATCH=20

# The most results GitHub's search gives for one query.
STATUS_SEARCH_MAX=1000

# One page of up to 100 PR IDs for a search; gh --paginate follows endCursor. issueCount is how many PRs match: a
# search reads at most STATUS_SEARCH_MAX of them.
# shellcheck disable=SC2016 # $q etc. are GraphQL variables, not shell ones
STATUS_SEARCH_QUERY='query($q: String!, $endCursor: String) {
  search(query: $q, type: ISSUE, first: 100, after: $endCursor) {
    issueCount pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { id } } } }'

# What status reads of each PR. Reviews past the first 100 are read with fetch_reviews instead (status_account). The
# state leaves out a PR merged or closed since the search; the body tells a restart (status_relations in lib/status.jq).
# shellcheck disable=SC2016 # $ids is a GraphQL variable
STATUS_PR_QUERY='query($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest {
  id number url title body state isDraft repository { nameWithOwner } additions deletions changedFiles createdAt
  updatedAt reviewDecision headRefOid
  author { __typename login }
  commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } }
  reviewRequests(first: 20) { nodes { requestedReviewer {
    ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { slug } } } }
  reviews(first: 100) { totalCount nodes {
    fullDatabaseId state submittedAt authorAssociation body commit { oid } author { __typename login } } }
  reviewThreads(first: 100) { nodes { isResolved isOutdated } }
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
			and (any(status_reviews[], $comments[]; lifts_stop($round; $login)) | not)) | $round)]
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

# Prints one account's part of the status as one JSON object (status_account in lib/status.jq, with source: where its
# token came from, status_credential's, or "ambient" for the active account): the open PRs that <user> authored, was
# asked to review (directly, not through a team) or reviewed on <host>, each with its roles (author, reviewer: review
# requested, reviewed). A step that fails is the account's error (ok false), and what could be read is still printed.
# Runs in a subshell: the account's token stays in it, and every call it makes is to <host>. API calls: one for the
# login (none with <user>), one per role and 100 PRs found, one per STATUS_BATCH PRs, one per PR with more than 100
# reviews, and one per 100 older comments a PR's answer needs (STATUS_OLDER).
status_account() ( # <host> <user, empty: the active account> <token source, from gh auth status> <stale-days>
	local given=$1 me=$2 source=$3 host tmp cred token role q rc failure count batch node info h o r n more reviews
	local records worktree pr cursor merged
	STATUS_ERROR=""
	# The host as gh takes it: lowercase, without https's default port (gh refuses GHE.example.com:443). host_key's
	# name, which is also the host in each PR's key. The account's entry keeps the host as given.
	host=$(host_key "$given") || host=$given
	tmp=$(mktemp -d) || exit 1
	: >"$tmp/roles.jsonl"
	: >"$tmp/nodes.jsonl"
	: >"$tmp/prs.jsonl"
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
		for role in author reviewer reviewed; do
			case "$role" in
			author) q="author:$me" ;;
			# Requests made to <user> directly: review-requested: also matches those made to a team they are in.
			reviewer) q="user-review-requested:$me" ;;
			*) q="reviewed-by:$me" ;;
			esac
			rc=0
			gh api graphql --hostname "$host" --paginate -f query="$STATUS_SEARCH_QUERY" \
				-f q="is:pr is:open archived:false $q" >"$tmp/out" 2>"$tmp/err" || rc=$?
			# What the pages that came back found counts, even when gh failed on a later page or with GraphQL errors.
			jq -c -s --arg role "$role" '.[] | .data?.search?.nodes? // [] | .[] | select(.id? != null)
				| {id, role: $role}' "$tmp/out" >>"$tmp/roles.jsonl" 2>/dev/null || true
			if failure=$(status_gh_failure "$tmp/out" "$tmp/err" "$rc"); then
				status_error "could not search the PRs of $me on $host ($q): $failure"
			fi
			count=$(jq -s 'map(.data?.search?.issueCount? | numbers) | max // 0' "$tmp/out" 2>/dev/null) || count=0
			if [[ "$count" -gt "$STATUS_SEARCH_MAX" ]]; then
				failure="$q matches $count open PRs, and a search reads the first $STATUS_SEARCH_MAX"
				status_error "too many PRs to list for the $role role on $host: $failure"
			fi
		done
	fi
	while IFS= read -r batch; do
		[[ -n "$batch" ]] || continue
		rc=0
		jq -cn --arg q "$STATUS_PR_QUERY" --argjson ids "$batch" '{query: $q, variables: {ids: $ids}}' |
			gh api graphql --hostname "$host" --input - >"$tmp/out" 2>"$tmp/err" || rc=$?
		# A PR gone since the search, or one the token can't read, is a null node with an error: the other nodes still
		# count, and the error makes the account incomplete. One merged or closed since the search is left out.
		jq -c '.data?.nodes? // [] | .[] | select(. != null and .state == "OPEN")' "$tmp/out" >>"$tmp/nodes.jsonl" \
			2>/dev/null || true
		if failure=$(status_gh_failure "$tmp/out" "$tmp/err" "$rc"); then
			status_error "could not read the data of $(jq -r length <<<"$batch") PRs on $host: $failure"
		fi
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
		pr=$(printf '%s\n%s\n%s\n' "$node" "$reviews" "$records" |
			jq -c -s --arg wt "$worktree" '{node: .[0], reviews: .[1], records: .[2],
				worktree: (if $wt == "" then null else $wt end)}') || {
			status_error "could not read the data of $o/$r#$n"
			continue
		}
		# The comments before the last 100, a page at a time, while the PR's answer needs them (STATUS_OLDER). A page
		# that fails is the account's error, and the PR is listed with the comments read so far.
		while cursor=$(jq -r -L "${LIB_DIR:?}" --arg me "$me" "$STATUS_OLDER" <<<"$pr") && [[ -n "$cursor" ]]; do
			rc=0
			jq -cn --arg q "$STATUS_COMMENTS_QUERY" --arg id "$(jq -r .node.id <<<"$pr")" --arg before "$cursor" \
				'{query: $q, variables: {id: $id, before: $before}}' |
				gh api graphql --hostname "$host" --input - >"$tmp/out" 2>"$tmp/err" || rc=$?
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
	# Each PR's loop check, as rounds gives it: a review or comment since the last round lifts a stop (lifted_since).
	jq -n -c -L "${LIB_DIR:?}" --slurpfile prs "$tmp/prs.jsonl" --slurpfile roles "$tmp/roles.jsonl" \
		--arg host "$given" --arg keyhost "$host" --arg me "$me" --arg source "$source" \
		--arg failure "$STATUS_ERROR" --argjson days "$4" '
		include "loop"; include "records"; include "status";
		[$prs[] | . as $p | status_author as $login
			| .loop = ($p.records | loop_decide({}; $p.node | status_size; $p.node.headRefOid; $p.records != [] and
				($p | status_reviews + status_comments | any(.[]; lifts_stop($p.records[-1].posted_at // ""; $login)))))]
		| status_account(.; $roles; $host; $keyhost; $me; $failure; $days) + {source: $source}'
	rm -rf "$tmp"
)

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

cmd_status() { # [--json | --md] [--all] [--stale-days <n>] [--mine | --reviewing] [-u <login>]
	local as_json=false as_md=false all=false days=30 role=null user="${GH_PR_REVIEW_USER:-}" ignore accounts h u part
	local parts="" gc status
	local usage="Usage: gh pr-review status [--json | --md] [--all] [--stale-days <n>] [--mine | --reviewing]"
	usage+=" [-u <login>]"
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
			shift 2
			;;
		-h | --help)
			echo "$usage"
			echo "The open PRs you authored, were asked to review or reviewed, with their rounds, loop label and"
			echo "whose turn it is, for each gh account: the config's accounts, else every login gh auth status"
			echo "lists; -u, one. --mine: only the PRs you authored; --reviewing: only those you are asked to"
			echo "review or reviewed. Bots, PRs without an update for --stale-days (default 30) and the config's"
			echo "ignore list are hidden, and counted on the last line; --all shows them. A PR that a newer one"
			echo "by its author restarts (the same title, or \"replaces #N\" in its description) is superseded."
			echo "--json: the whole model; --md: the table in Markdown."
			return 0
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
	ignore=$(config_get .ignore '[]') || return 1
	jq -e 'type == "array" and all(.[]; type == "string")' <<<"$ignore" >/dev/null 2>&1 || {
		echo "Error: the config's ignore must be a list of strings (owner/repo, owner/* or owner/repo#N, each with an" \
			"optional host/): $(config_file)" >&2
		return 1
	}
	accounts=$(status_accounts "$user") || return 1
	# One account after the other, in that order: of two accounts whose turn on a PR ties, the first lists it.
	while IFS=$'\t' read -r h u src; do
		part=$(status_account "$h" "$u" "$src" "$days" </dev/null)
		[[ -n "$part" ]] || part=$(jq -n -c --arg h "$h" --arg u "$u" '{account: {host: $h,
			user: (if $u == "" then null else $u end), ok: false, error: "the account could not be read"},
			keyhost: $h, open: [], prs: []}')
		parts+=$part$'\n'
	done <<<"$accounts"
	gc=$(status_gc "$parts")
	status=$(jq -s -L "${LIB_DIR:?}" --argjson gc "$gc" --argjson all "$all" --argjson ignore "$ignore" \
		--argjson role "$role" 'include "status"; status_merge($gc; {all: $all, ignore: $ignore, role: $role})' \
		<<<"$parts") || return 1
	if [[ "$as_json" == true ]]; then
		printf '%s\n' "$status"
	elif [[ "$as_md" == true ]]; then
		jq -r -L "${LIB_DIR:?}" 'include "status"; status_md' <<<"$status"
	else
		jq -r -L "${LIB_DIR:?}" 'include "status"; status_table' <<<"$status"
	fi
	jq -e '.accounts != [] and all(.accounts[]; .ok)' <<<"$status" >/dev/null || return 1
}
