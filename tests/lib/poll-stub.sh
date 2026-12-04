#!/usr/bin/env bash
# The stub gh of tests/poll.sh, and its helpers, for that test and for dash/tests/contract.sh, which runs poll against
# it for the dashboard's contract test. Sourced: the caller sets root (the repo) and stub (an empty temporary folder),
# then calls poll_stub_init. Functions only.
# shellcheck disable=SC2034,SC2154 # root, stub, out and rc are the caller's

# The stub answers `gh api --hostname <host> -i [-H "If-None-Match: <etag>"] notifications?…` as GitHub does: the
# headers, a blank line, then the body, on stdout. The login is the token's (tok-<login>, a stored one, as gh auth token
# prints it; env-<login>, one a test puts in the environment; none: me, the active account): GH_TOKEN, else
# GITHUB_TOKEN, for github.com; GH_ENTERPRISE_TOKEN, else GITHUB_ENTERPRISE_TOKEN, for another host. Its test data,
# per login: etag.<login> the notifications' ETag now (default e0): a 200 sends it weak (W/"<etag>"), a 304 strong
# ("<etag>"), as github.com does; If-None-Match matches it in either form. interval.<login>: X-Poll-Interval (default
# 60; "none": no such header). sleep.<login>: seconds the call waits first (a TERM stops it, as it stops gh; pids.log
# has the PIDs that wait). noetag.<login>: a 200 without an ETag. always200.<login>: a 200 even when the ETag
# matches. fail.<login>: "<code> <message>", an HTTP error (gh prints its message, "gh: <message> (HTTP <code>)", on
# stderr and exits 1). down.<login>: no answer (gh: "error connecting to <host>"). auth.json is what gh auth status
# --json hosts prints (default: me on github.com), after authsleep's seconds when there is one; notoken.<login>: gh auth
# token fails for that login; tokensleep.<login>: it takes that many seconds first; login.<host>: the login the current
# gh config has for <host> (gh config get --host <host> user; gh auth token --hostname <host>, without --user);
# keyring.<host>: only the keyring has a token for <host> (gh auth token --hostname finds it, the config lists no
# login). Each call is
# logged in calls.log with the token it got: tok-<login>, env-<login>, none, or "other", never another value.
poll_stub_init() {
	cat >"$stub/gh" <<'S'
#!/usr/bin/env bash
stub=$(dirname "$0")
host=""
match=""
for a in "$@"; do
	[[ "$host" != next ]] || host=$a
	[[ "$a" != --hostname ]] || host=next
	case "$a" in "If-None-Match: "*) match=${a#If-None-Match: } ;; esac
done
case "$host" in
"" | github.com) t=${GH_TOKEN:-${GITHUB_TOKEN:-}} ;;
*) t=${GH_ENTERPRISE_TOKEN:-${GITHUB_ENTERPRISE_TOKEN:-}} ;;
esac
case "$t" in "") token=none ;; tok-* | env-*) token=$t ;; *) token=other ;; esac
echo "$(tr '\n' ' ' <<<"$*") token=$token" >>"$stub/calls.log"
login=${token#tok-}
login=${login#env-}
[[ "$token" != none ]] || login=me
# Sleeps <seconds>, as one process: its PID and the sleep's in pids.log; a TERM stops both, as it stops gh.
pause() { # <seconds>
	sleep "$1" &
	pause=$!
	trap 'kill "$pause" 2>/dev/null; exit 143' TERM
	printf '%s\n%s\n' "$$" "$pause" >>"$stub/pids.log"
	wait "$pause"
	trap - TERM
}
case "$*" in
*"auth token"*"--user"*)
	[[ ! -e "$stub/tokensleep.${*: -1}" ]] || pause "$(cat "$stub/tokensleep.${*: -1}")"
	[[ -e "$stub/notoken.${*: -1}" ]] && exit 1
	echo "tok-${*: -1}" ;;
*"auth token --hostname "*)
	# A host's token, without --user: the current config's login (login.<host>), or one the keyring keeps for the host
	# alone (keyring.<host>: from another gh config, sharing the keyring).
	if [[ -e "$stub/login.${*: -1}" ]]; then echo "tok-$(cat "$stub/login.${*: -1}")"
	elif [[ -e "$stub/keyring.${*: -1}" ]]; then echo "tok-keyring"
	else echo "no oauth token found for ${*: -1}" >&2; exit 1; fi ;;
"config get --host "*" user")
	# The login the current config (hosts.yml) has for the host: login.<host>, else nothing.
	[[ ! -e "$stub/login.$4" ]] || cat "$stub/login.$4" ;;
"auth status --json hosts")
	[[ ! -e "$stub/authsleep" ]] || pause "$(cat "$stub/authsleep")"
	if [[ -e "$stub/auth.json" ]]; then cat "$stub/auth.json"; else
		echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true, "state": "success"}]}}'
	fi ;;
"api --hostname "*" -i "*notifications*)
	[[ ! -e "$stub/sleep.$login" ]] || pause "$(cat "$stub/sleep.$login")"
	if [[ -e "$stub/down.$login" ]]; then
		echo "error connecting to $host" >&2
		exit 1
	fi
	if [[ -e "$stub/fail.$login" ]]; then
		read -r code msg <"$stub/fail.$login"
		printf 'HTTP/2.0 %s Error\r\nContent-Type: application/json\r\n\r\n{"message": "%s"}' "$code" "$msg"
		echo "gh: $msg (HTTP $code)" >&2
		exit 1
	fi
	etag=e0
	[[ ! -e "$stub/etag.$login" ]] || etag=$(cat "$stub/etag.$login")
	interval=60
	[[ ! -e "$stub/interval.$login" ]] || interval=$(cat "$stub/interval.$login")
	headers() { # <status line> <etag header, or nothing>
		printf '%s\r\n' "$1"
		[[ -z "$2" ]] || printf 'Etag: %s\r\n' "$2"
		[[ "$interval" == none ]] || printf 'X-Poll-Interval: %s\r\n' "$interval"
		printf 'X-Ratelimit-Remaining: 4999\r\n\r\n'
	}
	if [[ -n "$match" && ("$match" == "\"$etag\"" || "$match" == "W/\"$etag\"") && ! -e "$stub/always200.$login" ]]; then
		headers "HTTP/2.0 304 Not Modified" "\"$etag\""
		echo "gh: HTTP 304" >&2
		exit 1
	fi
	e="W/\"$etag\""
	[[ ! -e "$stub/noetag.$login" ]] || e=""
	headers "HTTP/2.0 200 OK" "$e"
	printf '[{"id": "1", "reason": "mention", "unread": true, "subject": {"type": "PullRequest"}}]\n' ;;
*) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
S
	chmod +x "$stub/gh"
}

# Clears the stub's test data: every account answers a 200 with ETag e0, then 304s.
poll_reset() {
	rm -f "$stub"/etag.* "$stub"/interval.* "$stub"/noetag.* "$stub"/always200.* "$stub"/fail.* "$stub"/down.* \
		"$stub"/notoken.* "$stub"/sleep.* "$stub"/tokensleep.* "$stub"/login.* "$stub"/keyring.* "$stub/authsleep" "$stub/pids.log" "$stub/auth.json" "$stub/config/gh-pr-review/config.json" \
		"$stub/state/status-cache.json"
}

poll() { # args → out, rc; stderr in $stub/err, the calls in $stub/calls.log. $host: GH_HOST.
	: >"$stub/calls.log"
	out=$(PATH="$stub:$PATH" GH_HOST="${host:-}" GH_PR_REVIEW_USER='' GH_PR_REVIEW_STATE="$stub/state" \
		XDG_CONFIG_HOME="$stub/config" bash "$root/gh-pr-review" poll "$@" 2>"$stub/err") && rc=0 || rc=$?
}

# Writes a status cache (status_cache_save's shape) whose accounts are <accounts>, a JSON list of {host, me, source}.
poll_cache() { # <accounts>
	mkdir -p "$stub/state"
	jq -n -c --argjson a "$1" '{short: "", schema: 1, tool: "other", generated_at: "2026-12-04T09:00:00Z",
		gc_candidates: null, accounts: [$a[] | {host, keyhost: .host, me, source, failure: "", roles: [], prs: []}]}' \
		>"$stub/state/status-cache.json"
}

poll_config() { # JSON: the config file
	mkdir -p "$stub/config/gh-pr-review"
	printf '%s\n' "$1" >"$stub/config/gh-pr-review/config.json"
}
