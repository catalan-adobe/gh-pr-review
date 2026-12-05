#!/usr/bin/env bash
# The stub gh of tests/status.sh, its test data and its helpers, for that test and for dash/tests/contract.sh, which
# runs status --json against it for the dashboard's contract test. Sourced: the caller sets root (the repo) and stub
# (an empty temporary folder), then calls status_stub_init. Functions only.
# shellcheck disable=SC2016,SC2034,SC2154 # jq in single quotes; root, stub, out and rc are the caller's

# The stub logs each call with the token it got, as gh picks it for the host (GH_TOKEN, else GITHUB_TOKEN, for
# github.com; GH_ENTERPRISE_TOKEN, else GITHUB_ENTERPRISE_TOKEN, for another host): its own dummies, tok-<login> (a
# stored token, as gh auth token prints it) or env-<login> (one a test puts in the environment), none, or "other", never
# another value. search.json: role → PR IDs, for me (or no token); search.<login>.json for another login (none: no PRs).
# prs.json: ID → GraphQL PR, or "forbidden" for one the token can't read (a null node and an error, as GitHub gives it;
# an ID it lacks is NOT_FOUND). rest.json: number → REST reviews. fail.<role> fails that search (fail.<role>.<login>
# that login's only), errors.<role> adds a GraphQL error to its data, count.<role> sets its issueCount (else the IDs it
# has), fail.pages the older comments, token.fail the token (notoken.<login> one login's), user.fail the login.
# pages.log logs each read of older comments, nodes.log the IDs of each query for PRs' data, searches.log the start and
# the end of each search (start|end <login> <role>), which first sleeps search.sleep.<login>'s seconds, else
# search.sleep's, when there is one (pause: pids.log has the PIDs that sleep); a query for PRs' data first sleeps
# nodes.sleep's, between start|end <login> nodes. A search gives each PR's updatedAt and last commit, from prs.json, or
# from seen.<role>.json (ID → the fields that role's search sees instead). errors.nodes (ID → a field) gives that field
# null in a query for PRs' data, with an error on its path; errors.batch adds an error without a path to that query;
# fail.nodes makes gh fail on it after its data, without errors.
# auth.json is what gh auth status --json hosts prints (default: me on github.com; auth.fail fails it). states.json:
# <host>/<owner>/<repo>#N → the state of a PR that gc_candidates asks about, or {state, login} for one only that login
# can read (another gets NOT_FOUND on the repository; with error: "FORBIDDEN", FORBIDDEN on the pull request); gc.log
# logs each such query (host, token, PRs), fail.gc fails it, gc.limit adds an error on the whole query (no path) to its
# data. A response with GraphQL errors prints them on stderr and exits 1, as gh does. status_stub_init writes the stub
# and the test data (t.jq) into $stub.
status_stub_init() {
	cat >"$stub/gh" <<'S'
#!/usr/bin/env bash
stub=$(dirname "$0")
q=""
host=""
for a in "$@"; do
	case "$a" in q=*) q=${a#q=} ;; esac
	[[ "$host" != next ]] || host=$a
	[[ "$a" != --hostname ]] || host=next
done
case "$host" in
"" | github.com) t=${GH_TOKEN:-${GITHUB_TOKEN:-}} ;;
*) t=${GH_ENTERPRISE_TOKEN:-${GITHUB_ENTERPRISE_TOKEN:-}} ;;
esac
case "$t" in "") token=none ;; tok-* | env-*) token=$t ;; *) token=other ;; esac
echo "$(tr '\n' ' ' <<<"$*") token=$token" >>"$stub/calls.log"
# What gh's own check refuses: a host with a port or a path.
case "$host" in *:* | */*)
	echo "error parsing --hostname: invalid hostname" >&2
	exit 1
	;;
esac
# Sleeps <seconds>, as one process: its PID and the sleep's in pids.log; a TERM stops both, as it stops gh.
pause() { # <seconds>
	sleep "$1" &
	pause=$!
	trap 'kill "$pause" 2>/dev/null; exit 143' TERM
	printf '%s\n%s\n' "$$" "$pause" >>"$stub/pids.log"
	wait "$pause"
	trap - TERM
}
# Prints the response, and its errors as gh does: on stderr, exit 1.
respond() {
	printf '%s\n' "$1"
	jq -e '.errors | length > 0' <<<"$1" >/dev/null || exit 0
	jq -r '"gh: " + (.errors | map(.message) | join("\n"))' <<<"$1" >&2
	exit 1
}
login=${token#tok-}
login=${login#env-}
search=$stub/search.json
[[ "$token" == none || "$login" == me ]] || search=$stub/search.$login.json
[[ -e "$search" ]] || search=$stub/empty.json
case "$*" in
*"auth token"*) [[ -e "$stub/token.fail" || -e "$stub/notoken.${*: -1}" ]] && exit 1; echo "tok-${*: -1}" ;;
"auth status --json hosts")
	[[ -e "$stub/auth.fail" ]] && exit 1
	if [[ -e "$stub/auth.json" ]]; then cat "$stub/auth.json"; else
		echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true, "state": "success"}]}}'
	fi ;;
*" user --jq"*) [[ -e "$stub/user.fail" ]] && exit 1; echo me ;;
*graphql*--paginate*)
	# review-requested: also matches the requests of my teams (search.json's "team"), user-review-requested: does not.
	teams=false
	case "$q" in
	*user-review-requested:*) role=reviewer ;;
	*review-requested:*) role=reviewer teams=true ;;
	*reviewed-by:*) role=reviewed ;;
	*author:*) role=author ;;
	esac
	echo "start $login $role" >>"$stub/searches.log"
	pause=$stub/search.sleep.$login
	[[ -e "$pause" ]] || pause=$stub/search.sleep
	[[ ! -e "$pause" ]] || pause "$(cat "$pause")"
	echo "end $login $role" >>"$stub/searches.log"
	[[ -e "$stub/fail.$role" || -e "$stub/fail.$role.$login" ]] && { echo "gh: HTTP 502" >&2; exit 1; }
	seen=$stub/seen.$role.json
	[[ -e "$seen" ]] || seen=$stub/empty.json
	respond "$(jq -c --arg r "$role" --argjson teams "$teams" --slurpfile p "$stub/prs.json" --slurpfile s "$seen" \
		--arg e "$( [[ -e "$stub/errors.$role" ]] && cat "$stub/errors.$role")" \
		--arg n "$( [[ -e "$stub/count.$role" ]] && cat "$stub/count.$role")" '
		((.[$r] // []) + (if $teams then .team // [] else [] end)) as $ids
		| {data: {search: {issueCount: ($n | tonumber? // ($ids | length)), pageInfo: {hasNextPage: false, endCursor: null},
			nodes: ($ids | map(. as $i | {id: $i}
				+ ($p[0][$i] | if type == "object" then {updatedAt, commits} + ($s[0][$i] // {}) else {} end))) + [{}]}}}
		+ (if $e == "" then {} else {errors: [{message: $e}]} end)' "$search")" ;;
*graphql*--input*)
	in=$(cat)
	# A PR's comments are its whole list in prs.json: a query gets the last 100 before the cursor (an index).
	page='def page($before): (.comments.nodes // []) as $c | ($before // ($c | length) | tonumber) as $end
		| ([$end - 100, 0] | max) as $start
		| {pageInfo: {hasPreviousPage: ($start > 0), startCursor: "\($start)"}, nodes: $c[$start:$end]};'
	if jq -e '.query | test("repository\\(")' <<<"$in" >/dev/null; then
		# The PRs it asks about, alias → <host>/<owner>/<repo>#N.
		asked=$(jq -c --arg h "$host" '[.query | scan("(p[0-9]+): repository\\(owner: \"([^\"]+)\", name: \"([^\"]+)\"\\)"
			+ " \\{ pullRequest\\(number: ([0-9]+)\\)") | {key: .[0], value: "\($h)/\(.[1])/\(.[2])#\(.[3])"}]
			| from_entries' <<<"$in")
		echo "$host token=$token $(jq -r '[.[]] | join(",")' <<<"$asked")" >>"$stub/gc.log"
		[[ -e "$stub/fail.gc" ]] && { echo "gh: HTTP 502" >&2; exit 1; }
		limit=false
		[[ ! -e "$stub/gc.limit" ]] || limit=true
		respond "$(jq -c --arg login "$login" --slurpfile s "$stub/states.json" --argjson limit "$limit" '
			map_values($s[0][.] | if type == "object" then
				(if .login == $login then .state else {error: (.error // "NOT_FOUND")} end) else . end) as $st
			| {data: ($st | map_values(if type == "string" then {pullRequest: {state: .}}
				elif .error == "FORBIDDEN" then {pullRequest: null} else null end))}
			+ ([($st | to_entries[] | select(.value | type != "string")
				| if .value.error == "FORBIDDEN" then {type: "FORBIDDEN", path: [.key, "pullRequest"],
					message: "Resource not accessible by personal access token"}
				else {type: "NOT_FOUND", path: [.key], message: "Could not resolve to a Repository"} end),
				(select($limit) | {type: "RATE_LIMITED", message: "API rate limit exceeded"})]
				| if . == [] then {} else {errors: .} end)' <<<"$asked")"
	fi
	if jq -e '.variables.id' <<<"$in" >/dev/null; then
		jq -r '"\(.variables.id) \(.variables.before)"' <<<"$in" >>"$stub/pages.log"
		[[ -e "$stub/fail.pages" ]] && { echo "gh: HTTP 502" >&2; exit 1; }
		respond "$(jq -c --slurpfile p "$stub/prs.json" "$page"'
			.variables as $v | {data: {node: {comments: ($p[0][$v.id] | page($v.before))}}}' <<<"$in")"
	fi
	if [[ -e "$stub/nodes.sleep" ]]; then
		echo "start $login nodes" >>"$stub/searches.log"
		pause "$(cat "$stub/nodes.sleep")"
		echo "end $login nodes" >>"$stub/searches.log"
	fi
	jq -r '.variables.ids | join(",")' <<<"$in" >>"$stub/nodes.log"
	fields=$stub/errors.nodes
	[[ -e "$fields" ]] || fields=$stub/empty.json
	r=$(jq -c --slurpfile p "$stub/prs.json" --slurpfile f "$fields" \
		--arg b "$( [[ -e "$stub/errors.batch" ]] && cat "$stub/errors.batch")" "$page"'
		[.variables.ids | to_entries[] | .value as $i | {i: .key, id: $i, v: $p[0][$i], f: $f[0][$i]}] as $r
		| {data: {nodes: [$r[] | .f as $f | .v
			| if type == "object" then .comments = page(null) | if $f then .[$f] = null else . end else null end]}}
		+ ([($r[] | select(.v | type != "object") | {path: ["nodes", .i]} + if .v == null
			then {type: "NOT_FOUND", message: "Could not resolve to a node with the global id of '\''\(.id)'\''"}
			else {type: "FORBIDDEN", message: "Resource not accessible by personal access token"} end),
			($r[] | select(.f != null and (.v | type == "object"))
				| {path: ["nodes", .i, .f], message: "Something went wrong while executing your query."}),
			(select($b != "") | {message: $b})]
			| if . == [] then {} else {errors: .} end)' <<<"$in")
	[[ -e "$stub/fail.nodes" ]] && { printf '%s\n' "$r"; echo "gh: HTTP 502" >&2; exit 1; }
	respond "$r" ;;
*/reviews*) jq --arg n "$(sed -E 's#.*pulls/([0-9]+)/reviews.*#\1#' <<<"$*")" '.[$n]' "$stub/rest.json" ;;
*comments*) echo '[]' ;;
*"pr view"*) jq --arg n "$3" '.[] | select(.number == ($n | tonumber))
	| {additions, deletions, changedFiles, headRefOid, author: {login: .author.login}}' "$stub/prs.json" ;;
*) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
S
	chmod +x "$stub/gh"
	echo '{}' >"$stub/empty.json"

	# Test data: times are hours ago; every PR's last push is 48 hours ago.
	cat >"$stub/t.jq" <<'J'
def ago($h): now - $h * 3600 | floor | todate;
def marker($b; $ready): {schema: 1, round: 1, source: "model", code_review: true, approach: "sound", ready: $ready,
	findings: [], counts: {open_blocking: $b, critical: 0, important: $b, minor: 0}};
def gen($m): "<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + ($m | tojson) + " -->\nx";
def rv($login; $state; $h): {fullDatabaseId: "\(100000 + $h * 10 + ($login | length))", state: $state,
	submittedAt: ago($h), authorAssociation: "MEMBER", body: "ok", commit: {oid: "c\($h)"},
	author: {__typename: "User", login: $login}};
# A review on PR $n's head commit (rv's is c<hours>, another commit).
def on($n): {commit: {oid: "head\($n)"}};
def round($h; $b; $ready): rv("me"; "COMMENTED"; $h) + {body: gen(marker($b; $ready))};
def pr($n; $o): {id: "P\($n)", number: $n, url: "https://github.com/o/r/pull/\($n)", title: "PR \($n)",
	repository: {nameWithOwner: "o/r"},
	state: "OPEN", isDraft: false, additions: 10, deletions: 2, changedFiles: 3, createdAt: ago(72), updatedAt: ago(1),
	reviewDecision: null, headRefOid: "head\($n)", author: {__typename: "User", login: "me"},
	commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "SUCCESS"}}}]},
	reviewRequests: {nodes: []}, reviews: {nodes: []}, reviewThreads: {nodes: []}, comments: {nodes: []},
	roles: ["author"]} * $o | .reviews.totalCount //= (.reviews.nodes | length);
def bob: {author: {__typename: "User", login: "bob"}};
J
}

setup() { # jq expression: the PRs, each with its roles, and the login whose searches find it (default me)
	local login
	jq -n -L "$stub" "include \"t\"; $1" >"$stub/all.json"
	jq 'map({key: .id, value: (if .forbidden then "forbidden" else del(.roles, .login) end)}) | from_entries' \
		"$stub/all.json" >"$stub/prs.json"
	rm -f "$stub"/search*.json
	for login in $(jq -r 'map(.login // "me") | unique[]' "$stub/all.json"); do
		jq --arg l "$login" '[.[] | select((.login // "me") == $l) | .id as $i | .roles[] | {r: ., i: $i}] | group_by(.r)
			| map({key: .[0].r, value: map(.i)}) | from_entries' "$stub/all.json" \
			>"$stub/search$([[ $login == me ]] || echo ".$login").json"
	done
	[[ -e "$stub/rest.json" ]] || echo '{}' >"$stub/rest.json"
	echo '{}' >"$stub/states.json"
	rm -f "$stub"/fail.* "$stub"/errors.* "$stub"/seen.* "$stub"/count.* "$stub"/notoken.* "$stub/token.fail" "$stub/user.fail" \
		"$stub"/search.sleep* "$stub/nodes.sleep" "$stub/auth.json" "$stub/auth.fail" \
		"$stub/config/gh-pr-review/config.json"
}
status() { # args → out, rc; stderr in $stub/err. $statedir: the state folder (default $stub/state); its cache is
	# removed first unless $warm is set
	: >"$stub/calls.log"
	: >"$stub/pages.log"
	: >"$stub/gc.log"
	: >"$stub/nodes.log"
	: >"$stub/searches.log"
	local dir=${statedir:-$stub/state}
	[[ -n "${warm:-}" ]] || rm -f "$dir/status-cache.json" 2>/dev/null || true
	out=$(PATH="$stub:$PATH" GH_HOST="${host:-}" GH_PR_REVIEW_USER='' GH_PR_REVIEW_STATE="${statedir:-$stub/state}" \
		XDG_CONFIG_HOME="$stub/config" bash "$root/gh-pr-review" status "$@" 2>"$stub/err") && rc=0 || rc=$?
}
config() { # JSON: the config file
	mkdir -p "$stub/config/gh-pr-review"
	printf '%s\n' "$1" >"$stub/config/gh-pr-review/config.json"
}

# Makes the state folder of a PR, with a pr.json that names its review worktree (made), a gone one, or none.
pr_state() { # <host/owner/repo/N> [worktree: yes (default), gone, none]
	mkdir -p "$stub/state/$1"
	case "${2:-yes}" in
	yes) mkdir -p "$stub/wt/$1" && echo "{\"worktree\": \"$stub/wt/$1\"}" >"$stub/state/$1/pr.json" ;;
	gone) echo "{\"worktree\": \"$stub/wt-gone/$1\"}" >"$stub/state/$1/pr.json" ;;
	none) echo '{"clone": "/x"}' >"$stub/state/$1/pr.json" ;;
	esac
}
