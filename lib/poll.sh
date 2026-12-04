#!/usr/bin/env bash
# The `gh pr-review poll` subcommand: whether GitHub's notifications of each account changed since the ETags it is
# given, for the dashboard, which reads its status again when they did. One conditional call per account, the accounts
# status reads; no lock, nothing written. Functions only.

# What each account asks GitHub: the notifications it takes part in (a review request, a mention, a review or comment on
# its PR, one on a thread it commented on), read or not, newest first, the first one only. New activity on such a
# thread puts it first, so the page's ETag changes; the CI runs of watched repos, which are not taken part in, don't.
# Asked with the ETag of the last answer (If-None-Match), GitHub answers 304 while nothing changed, and a 304 does not
# count against the rate limit.
POLL_PATH="notifications?all=true&participating=true&per_page=1"

# The seconds to wait before the next poll when GitHub's answer does not say (X-Poll-Interval).
POLL_INTERVAL=60

# The seconds an account's poll may take (--timeout's default): one that has not answered by then is stopped, and is
# an error of its own; the others' answers stand.
POLL_TIMEOUT=20

# The format of poll's JSON, in its "schema".
POLL_SCHEMA=1

# Prints the value of the header <name> (lowercase) in the headers on stdin, whole (an ETag is opaque: it may hold a
# colon), without the spaces around it, or nothing.
poll_header() { # <name>
	awk -v n="$1" 'index(tolower($0), n ":") == 1 { sub(/^[^:]*:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; exit }'
}

# True when the current context sends <source>'s token to <host>: a stored token (stored, or none: -u and the config's
# list) is its login's on its host; an environment variable's (STATUS_ENV_TOKENS) or gh's own (ambient: the active
# account) goes to github.com for GH_TOKEN, GITHUB_TOKEN and gh's own, to the host GH_HOST names, or to a host the
# current gh config has a login for: gh config get reads it in that config (hosts.yml), with no token, as host_bound
# does. Not gh auth token: it finds a token the keyring keeps for the host from another gh config (GH_CONFIG_DIR). So an
# account the last status run read in another context (GH_CONFIG_DIR, GH_HOST and GH_ENTERPRISE_TOKEN changed since)
# gets no token that is not for its host now. API calls: none.
poll_context() { # <host: host_key's> <source>
	local named
	[[ -n "$2" ]] || return 0
	case "$STATUS_ENV_TOKENS ambient " in *" $2 "*) ;; *) return 0 ;; esac
	if [[ "$1" == github.com ]]; then
		case "$2" in GH_TOKEN | GITHUB_TOKEN | ambient) return 0 ;; esac
	fi
	named=$(host_key "${GH_HOST:-github.com}") || named=${GH_HOST:-github.com}
	[[ "$1" != "$named" ]] || return 0
	[[ -n "$(gh config get --host "$1" user 2>/dev/null)" ]]
}

# Prints the PIDs of the processes under <pid>, one per line: its children, theirs, and so on.
poll_descendants() { # <pid>
	ps -A -o pid= -o ppid= 2>/dev/null | awk -v root="$1" '{ up[$1] = $2 }
		END { seen[root] = 1; more = 1
			while (more) { more = 0; for (p in up) if (!(p in seen) && (up[p] in seen)) { seen[p] = 1; more = 1 } }
			for (p in seen) if (p != root) print p }'
}

# Waits until each of <file>... is there, or <seconds> have passed, in tenths of a second (a deadline in whole seconds
# would end a short one early); true when all are there.
poll_wait() { # <seconds> <file>...
	local ticks=$(($1 * 10)) f all
	shift
	while :; do
		all=true
		for f in "$@"; do
			[[ -e "$f" ]] || {
				all=false
				break
			}
		done
		[[ "$all" == false && "$ticks" -gt 0 ]] || break
		sleep 0.1
		ticks=$((ticks - 1))
	done
	[[ "$all" == true ]]
}

# Prints one account's answer as one JSON object: {host (as given), user (null for the active account), key ("<host>
# <login>", host_key's host and the login in lowercase: the account's name in the ETags), ok, changed, etag (the strong
# ETag to give the next poll, "" when there is none), interval (X-Poll-Interval's seconds, or null), error (or null)}.
# <etag> is the one the last poll gave, or empty. A 200 whose ETag is another one is a change; a 304, or a 200 with the
# same ETag, is not; without an ETag given, a 200 is the baseline: no change. A failure keeps <etag>. The account's
# token is the one status reads it with (status_credential), when the current context sends it to the host
# (poll_context): else the account is an error, and nothing is sent. Runs as a background job, a process of its own (cmd_poll):
# the token stays in it. Its files are <folder>/out and <folder>/err. A SIGTERM stops the gh call it waits for, then
# it exits 143. API calls: one.
# A function with a { } body: a background job that runs one with a ( ) body is two processes, and its PID is the one
# without the trap.
poll_account() { # <host> <login, empty: the active account> <token source> <etag, empty: none> <folder>
	local given=$1 me=$2 source=$3 etag=${4#W/} dir=$5 host cred token rc=0 head code new interval="" error=""
	local changed=false args
	POLL_GH=""
	trap '[[ -z "$POLL_GH" ]] || kill "$POLL_GH" 2>/dev/null; exit 143' TERM
	host=$(host_key "$given") || host=$given
	exec </dev/null
	[[ -n "$me" ]] || source=ambient
	if ! poll_context "$host" "$source"; then
		if [[ "$source" == ambient ]]; then
			error="gh's own token is not for $host now"
		else
			error="the token of $source is not for $host now"
		fi
		error+=" (GH_HOST, gh's logins): gh pr-review status reads the accounts again"
	elif [[ -n "$me" ]]; then
		if cred=$(status_credential "$host" "$me" "$source"); then
			token=${cred#*$'\n'}
			export GH_TOKEN="$token" GH_ENTERPRISE_TOKEN="$token"
		else
			error="no stored gh login for '$me' on $host (gh auth login)"
		fi
	fi
	if [[ -z "$error" ]]; then
		args=(api --hostname "$host" -i)
		[[ -z "$etag" ]] || args+=(-H "If-None-Match: $etag")
		gh "${args[@]}" "$POLL_PATH" >"$dir/out" 2>"$dir/err" &
		POLL_GH=$!
		wait "$POLL_GH" || rc=$?
		POLL_GH=""
		# The headers, up to the blank line: gh prints them with -i, on a 304 and an HTTP error too.
		head=$(tr -d '\r' <"$dir/out" | sed '/^$/q')
		code=$(sed -n '1s#^HTTP/[^ ]* \([0-9][0-9][0-9]\).*#\1#p' <<<"$head")
		new=$(poll_header etag <<<"$head")
		new=${new#W/}
		interval=$(poll_header x-poll-interval <<<"$head")
		[[ "$interval" =~ ^[0-9]+$ ]] || interval=""
		case "$code" in
		200)
			if [[ -z "$new" ]]; then
				error="GitHub answered without an ETag"
			else
				[[ -z "$etag" || "$new" == "$etag" ]] || changed=true
				etag=$new
			fi
			;;
		304) ;;
		*)
			# gh's last words: "gh: <message> (HTTP <code>)", or why it got no answer.
			error=$(sed '/^[[:space:]]*$/d' "$dir/err" | tail -n 1)
			error=${error#gh: }
			[[ -n "$error" ]] || error="HTTP ${code:-error}: gh exited with $rc"
			;;
		esac
	fi
	[[ -z "$error" ]] || echo "Error: could not poll the notifications of ${me:-the active account} on $host: $error" >&2
	jq -n -c --arg host "$given" --arg me "$me" --arg key "$host $(tr '[:upper:]' '[:lower:]' <<<"$me")" \
		--argjson changed "$changed" --arg etag "$etag" --arg interval "$interval" --arg error "$error" \
		'{host: $host, user: (if $me == "" then null else $me end), key: $key, ok: ($error == ""), changed: $changed,
			etag: $etag, interval: ($interval | tonumber? // null), error: (if $error == "" then null else $error end)}'
}

# Prints the accounts of the last status run, from its cache, as status_accounts prints them (<host> TAB <login> TAB
# <token source>), in its order, or nothing: no cache, one of another schema or shape, or one without accounts. An
# account status read as the active one (source "ambient") has no login, as status_accounts gives it. Reads the cache
# only: no gh call, none of gh auth status's checks of each login with its host.
poll_cached_accounts() {
	local file
	file=$(status_cache_file)
	[[ -f "$file" ]] || return 0
	# shellcheck disable=SC2016 # $s is a jq variable
	jq -r --argjson s "$STATUS_CACHE_SCHEMA" 'select(type == "object" and .schema == $s and (.accounts | type == "array")
		and all(.accounts[]; type == "object" and (.host | type == "string" and . != "") and (.me | type == "string")
			and (.source | . == null or type == "string")))
		| .accounts[] | if .source == "ambient" then [.host, "", ""] else [.host, .me, (.source // "")] end | @tsv' \
		"$file" 2>/dev/null || true
}

# Prints the accounts poll reads, as status_accounts prints them: <login from -u>, else the config's accounts list,
# else the last status run's (poll_cached_accounts: what the dashboard's refreshes keep current), else status_accounts'
# (gh auth status, which checks each login with its host: once, while there is no cache).
poll_accounts() { # <login from -u>
	local list
	if [[ -z "$1" ]]; then
		list=$(config_get .accounts "") || return 1
		# An empty list is no list, as status reads it.
		if [[ -z "$list" ]] || jq -e 'type == "array" and length == 0' <<<"$list" >/dev/null 2>&1; then
			list=$(poll_cached_accounts)
			if [[ -n "$list" ]]; then
				printf '%s\n' "$list"
				return 0
			fi
		fi
	fi
	status_accounts "$1"
}

# Waits for the jobs (POLL_PIDS), and stops those that have not written their done file (POLL_DONES) first, each with
# the processes under it: a SIGTERM, then a second later a SIGKILL to those still there. A job waiting for a command
# substitution (gh auth token, gh auth status) runs its trap only once that ends: the command's own process is stopped
# too, so none of them outlives the deadline. Telling those processes takes ps, for a late job only; when it can't, the
# job alone is stopped, with a warning: what it started ends on its own.
poll_stop() {
	local i p kids tree="" ticks=10 alive=false scan=true late=()
	for ((i = 0; i < ${#POLL_PIDS[@]}; i++)); do
		[[ -e "${POLL_DONES[i]}" ]] || late+=("${POLL_PIDS[i]}")
	done
	if [[ ${#late[@]} -gt 0 ]]; then
		for p in "${late[@]}"; do
			if kids=$(poll_descendants "$p"); then
				tree="$tree $p $(tr '\n' ' ' <<<"$kids")"
			else
				tree="$tree $p"
				scan=false
			fi
		done
		[[ "$scan" == true ]] || echo "Warning: could not list the processes under the polls that ran out of time" \
			"(ps): the polls are stopped, what they started ends on its own" >&2
		# shellcheck disable=SC2086 # PIDs, one per word
		kill -TERM $tree 2>/dev/null || true
		while [[ "$ticks" -gt 0 ]]; do
			alive=false
			# shellcheck disable=SC2086
			for p in $tree; do
				if kill -0 "$p" 2>/dev/null; then
					alive=true
					break
				fi
			done
			[[ "$alive" == true ]] || break
			sleep 0.1
			ticks=$((ticks - 1))
		done
		# shellcheck disable=SC2086
		[[ "$alive" == false ]] || kill -KILL $tree 2>/dev/null || true
	fi
	for p in ${POLL_PIDS[@]+"${POLL_PIDS[@]}"}; do
		wait "$p" 2>/dev/null || true
	done
	POLL_PIDS=()
	POLL_DONES=()
}

# The poll subcommand: the usage says its options.
cmd_poll() {
	local since='{}' user="${GH_PR_REVIEW_USER:-}" one=false timeout=$POLL_TIMEOUT accounts h u src key etag i=0 n rc
	local answers="" answer error done_files
	local usage="Usage: gh pr-review poll [--since <etags>] [--timeout <seconds>] [-u <login>]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--since)
			[[ $# -ge 2 ]] || {
				echo "Error: --since requires the etags a poll printed" >&2
				return 1
			}
			since=$2
			shift 2
			;;
		--timeout)
			# The digits first, then the number in base 10: 08 is eight, not a bad octal number.
			if [[ $# -lt 2 || ! "$2" =~ ^[0-9]+$ ]] || ((10#$2 == 0)); then
				echo "Error: --timeout requires a number of seconds, 1 or more" >&2
				return 1
			fi
			timeout=$((10#$2))
			shift 2
			;;
		-u | --user)
			[[ $# -ge 2 ]] || {
				echo "Error: --user requires a gh login" >&2
				return 1
			}
			user=$2
			shift 2
			;;
		-h | --help)
			echo "$usage"
			echo "Whether GitHub's notifications changed since the last poll, for each account status reads (the"
			echo "config's, else the last status run's, else gh auth status's; -u, one): one conditional call each, at"
			echo "once, on the ETag that poll gave (--since, its etags), which costs nothing while nothing changed. An"
			echo "account that does not answer within --timeout seconds (default $POLL_TIMEOUT) is an error of its own."
			echo "The notifications asked about are the ones you take part in: review requests, mentions, reviews and"
			echo "comments on your PRs or threads you commented on. Prints JSON: {schema, changed, interval (the seconds"
			echo "GitHub asks to wait before the next poll), etags, accounts}. Writes nothing. The dashboard polls with"
			echo "it, and reads the status again when it says changed."
			return 0
			;;
		*)
			echo "Unknown option for poll: $1" >&2
			echo "$usage" >&2
			return 1
			;;
		esac
	done
	[[ -z "$user" ]] || one=true
	jq -e 'type == "object" and all(.[]; type == "string")' <<<"$since" >/dev/null 2>&1 || {
		echo "Error: --since must be the etags a poll printed (a JSON object of strings)" >&2
		return 1
	}
	# Not local: the traps run after the function has returned (EXIT), or without its locals (Bash 3.2, a signal).
	POLL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gh-pr-review-poll.XXXXXX") || return 1
	POLL_PIDS=()
	POLL_DONES=()
	trap 'rm -rf "$POLL_DIR"' EXIT
	trap 'poll_stop; exit 130' INT
	trap 'poll_stop; exit 143' TERM
	# The accounts, within a deadline of their own: without a cache, gh auth status checks each login with its host.
	# Its status is written whatever it is: an error is said at once, not taken for a timeout.
	{
		rc=0
		poll_accounts "$user" >"$POLL_DIR/accounts" 2>"$POLL_DIR/accounts.err" || rc=$?
		echo "$rc" >"$POLL_DIR/accounts.done"
	} &
	POLL_PIDS=($!)
	POLL_DONES=("$POLL_DIR/accounts.done")
	if ! poll_wait "$timeout" "$POLL_DIR/accounts.done"; then
		poll_stop
		cat "$POLL_DIR/accounts.err" >&2 2>/dev/null || true
		echo "Error: could not list the accounts in $timeout s (gh auth status)" >&2
		return 1
	fi
	poll_stop
	cat "$POLL_DIR/accounts.err" >&2
	[[ "$(cat "$POLL_DIR/accounts.done")" == 0 ]] || return 1
	accounts=$(cat "$POLL_DIR/accounts")
	# Every account at once, each a background job with its own token and folder; done holds its exit status.
	while IFS=$'\t' read -r h u src; do
		key="$(host_key "$h" || printf '%s' "$h") $(tr '[:upper:]' '[:lower:]' <<<"$u")"
		etag=$(jq -r --arg k "$key" '.[$k] // ""' <<<"$since")
		mkdir "$POLL_DIR/$i" || return 1
		jq -n -c --arg h "$h" --arg u "$u" --arg k "$key" --arg e "$etag" \
			'{host: $h, user: (if $u == "" then null else $u end), key: $k, etag: $e}' >"$POLL_DIR/$i/account"
		{
			rc=0
			poll_account "$h" "$u" "$src" "$etag" "$POLL_DIR/$i" >"$POLL_DIR/$i/answer" 2>"$POLL_DIR/$i/stderr" || rc=$?
			echo "$rc" >"$POLL_DIR/$i/done"
		} &
		POLL_PIDS+=($!)
		POLL_DONES+=("$POLL_DIR/$i/done")
		i=$((i + 1))
	done <<<"$accounts"
	n=$i
	done_files=()
	for ((i = 0; i < n; i++)); do
		done_files+=("$POLL_DIR/$i/done")
	done
	poll_wait "$timeout" ${done_files[@]+"${done_files[@]}"} || true
	poll_stop
	# In the accounts' order: each one's stderr, then its answer; one that did not answer in time, or printed nothing,
	# is an error with the ETag it was given.
	for ((i = 0; i < n; i++)); do
		cat "$POLL_DIR/$i/stderr" >&2 2>/dev/null || true
		answer=$(cat "$POLL_DIR/$i/answer" 2>/dev/null) || answer=""
		if [[ ! -e "$POLL_DIR/$i/done" ]]; then
			answer=""
			error="no answer in $timeout s"
		else
			error="the account could not be polled"
		fi
		if [[ -z "$answer" ]]; then
			answer=$(jq -c --arg e "$error" '. + {ok: false, changed: false, interval: null, error: $e}' \
				"$POLL_DIR/$i/account")
			jq -r '"Error: could not poll the notifications of \(.user // "the active account") on \(.host): \(.error)"' \
				<<<"$answer" >&2
		fi
		answers+=$answer$'\n'
	done
	# The ETags of --since whose account this run did not read keep: an account the config, the cache or gh auth status
	# no longer lists (a login that could not be read, one logged out) is said, with an error, unless -u (or
	# GH_PR_REVIEW_USER) named the one account this run reads. Any account's change is the poll's; the interval is the longest one GitHub asks for, of
	# the accounts answered.
	# shellcheck disable=SC2016 # $schema etc. are jq variables
	jq -s -c --argjson schema "$POLL_SCHEMA" --argjson default "$POLL_INTERVAL" --argjson since "$since" \
		--argjson one "$one" '
		(map(.key)) as $read
		| . + [$since | to_entries[] | select(.key as $k | $read | index($k) | not)
			| (.key | split(" ")) as $p
			| {host: $p[0], user: ($p[1:] | join(" ") | if . == "" then null else . end), key, etag: .value,
				ok: false, changed: false, interval: null, gone: true,
				error: "not among the accounts read now (the config'"'"'s, the last status run'"'"'s or gh auth status'"'"'s)"}]
		| {schema: $schema, changed: any(.[]; .changed),
			interval: ([.[] | select(.ok) | .interval // $default] | max // $default),
			etags: (map(select(.etag != "") | {key, value: .etag}) | from_entries),
			accounts: map(select(.gone and $one | not) | {host, user, ok, changed, error})}' <<<"$answers" || return 1
	jq -s -e --argjson since "$since" --argjson one "$one" '(map(.key)) as $read | all(.[]; .ok)
		and ($one or ($since | keys | all(. as $k | $read | index($k))))' <<<"$answers" >/dev/null || return 1
}
