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

# The format of poll's JSON, in its "schema".
POLL_SCHEMA=1

# Prints one account's answer as one JSON object: {host (as given), user (null for the active account), key ("<host>
# <login>", host_key's host and the login in lowercase: the account's name in the ETags), ok, changed, etag (the strong
# ETag to give the next poll, "" when there is none), interval (X-Poll-Interval's seconds, or null), error (or null)}.
# <etag> is the one the last poll gave, or empty. A 200 whose ETag is another one is a change; a 304, or a 200 with the
# same ETag, is not; without an ETag given, a 200 is the baseline: no change. A failure keeps <etag>. The account's
# token is the one status reads it with (status_credential), set in this function's own subshell. API calls: one.
poll_account() ( # <host> <login, empty: the active account> <token source> <etag, empty: none>
	local given=$1 me=$2 source=$3 etag=${4#W/} host cred token tmp rc=0 head code new interval="" error=""
	local changed=false args
	host=$(host_key "$given") || host=$given
	exec </dev/null
	if [[ -n "$me" ]]; then
		if cred=$(status_credential "$host" "$me" "$source"); then
			token=${cred#*$'\n'}
			export GH_TOKEN="$token" GH_ENTERPRISE_TOKEN="$token"
		else
			error="no stored gh login for '$me' on $host (gh auth login)"
		fi
	fi
	if [[ -z "$error" ]]; then
		tmp=$(mktemp -d "${TMPDIR:-/tmp}/gh-pr-review-poll.XXXXXX") || exit 1
		trap 'rm -rf "$tmp"' EXIT
		args=(api --hostname "$host" -i)
		[[ -z "$etag" ]] || args+=(-H "If-None-Match: $etag")
		gh "${args[@]}" "$POLL_PATH" >"$tmp/out" 2>"$tmp/err" || rc=$?
		# The headers, up to the blank line: gh prints them with -i, on a 304 and an HTTP error too.
		head=$(tr -d '\r' <"$tmp/out" | sed '/^$/q')
		code=$(sed -n '1s#^HTTP/[^ ]* \([0-9][0-9][0-9]\).*#\1#p' <<<"$head")
		new=$(awk -F': *' 'tolower($1) == "etag" { print $2; exit }' <<<"$head")
		new=${new#W/}
		interval=$(awk -F': *' 'tolower($1) == "x-poll-interval" && $2 ~ /^[0-9]+$/ { print $2; exit }' <<<"$head")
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
			error=$(sed '/^[[:space:]]*$/d' "$tmp/err" | tail -n 1)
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
)

# The poll subcommand: the usage says its options.
cmd_poll() {
	local since='{}' user="${GH_PR_REVIEW_USER:-}" accounts h u src key etag answers="" answer
	local usage="Usage: gh pr-review poll [--since <etags>] [-u <login>]"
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
			echo "Whether GitHub's notifications changed since the last poll, for each account status reads: one"
			echo "conditional call each, on the ETag that poll gave (--since, its etags), which costs nothing while"
			echo "nothing changed. The notifications asked about are the ones you take part in: review requests,"
			echo "mentions, reviews and comments on your PRs or threads you commented on. Prints JSON: {schema,"
			echo "changed, interval (the seconds GitHub asks to wait before the next poll), etags, accounts}."
			echo "Writes nothing. The dashboard polls with it, and reads the status again when it says changed."
			return 0
			;;
		*)
			echo "Unknown option for poll: $1" >&2
			echo "$usage" >&2
			return 1
			;;
		esac
	done
	jq -e 'type == "object" and all(.[]; type == "string")' <<<"$since" >/dev/null 2>&1 || {
		echo "Error: --since must be the etags a poll printed (a JSON object of strings)" >&2
		return 1
	}
	accounts=$(status_accounts "$user") || return 1
	while IFS=$'\t' read -r h u src; do
		key="$(host_key "$h" || printf '%s' "$h") $(tr '[:upper:]' '[:lower:]' <<<"$u")"
		etag=$(jq -r --arg k "$key" '.[$k] // ""' <<<"$since")
		answer=$(poll_account "$h" "$u" "$src" "$etag") || answer=""
		[[ -n "$answer" ]] || answer=$(jq -n -c --arg h "$h" --arg u "$u" --arg k "$key" --arg e "$etag" \
			'{host: $h, user: (if $u == "" then null else $u end), key: $k, ok: false, changed: false, etag: $e,
				interval: null, error: "the account could not be polled"}')
		answers+=$answer$'\n'
	done <<<"$accounts"
	# Any account's change is the poll's; the interval is the longest one GitHub asks for, of the accounts answered.
	# shellcheck disable=SC2016 # $schema etc. are jq variables
	jq -s -c --argjson schema "$POLL_SCHEMA" --argjson default "$POLL_INTERVAL" '
		{schema: $schema, changed: any(.[]; .changed),
			interval: ([.[] | select(.ok) | .interval // $default] | max // $default),
			etags: (map(select(.etag != "") | {key, value: .etag}) | from_entries),
			accounts: map({host, user, ok, changed, error})}' <<<"$answers" || return 1
	jq -s -e 'all(.[]; .ok)' <<<"$answers" >/dev/null || return 1
}
