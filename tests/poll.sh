#!/usr/bin/env bash
# Runs `gh pr-review poll` against a stub gh (tests/lib/poll-stub.sh): one conditional call per account, ETags in and
# out, what changed, the poll interval, each account's token, failures, the options. Conditions are single-quoted on
# purpose: expect() evals them after each run sets out and rc.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stub: it only ever sees its own dummy tokens.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN XDG_STATE_HOME GH_PR_REVIEW_STATE
stub=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

# shellcheck source=/dev/null # tests/lib/poll-stub.sh, linted on its own
source "$root/tests/lib/poll-stub.sh"
poll_stub_init
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n' "$out" | sed 's/^/     | /'
		sed 's/^/     ! /' "$stub/err"
		sed 's/^/     $ /' "$stub/calls.log"
		fail=1
	fi
}
acct() { jq -c --arg u "$1" '.accounts[] | select(.user == $u) | [.ok, .changed, .error]' <<<"$out"; }
calls() { grep -c "notifications" "$stub/calls.log" || true; }
path='notifications?all=true&participating=true&per_page=1'

# ── The first poll: a baseline ──
poll_reset
poll
expect "baseline: runs, one JSON line" '[[ $rc == 0 && $(wc -l <<<"$out") -eq 1 ]]'
expect "baseline: schema 1, nothing changed (no ETag to compare)" \
	'[[ $(jq -c "[.schema, .changed]" <<<"$out") == "[1,false]" && $(acct me) == "[true,false,null]" ]]'
expect "baseline: the ETag, strong (W/ dropped), under host and login" \
	'[[ $(jq -c .etags <<<"$out") == "{\"github.com me\":\"\\\"e0\\\"\"}" ]]'
expect "baseline: GitHub's poll interval" '[[ $(jq .interval <<<"$out") == 60 ]]'
expect "baseline: one call, the notifications I take part in, read or not, the first only, unconditional" \
	'[[ $(calls) == 1 ]] && grep -qF "api --hostname github.com -i $path  token=tok-me" "$stub/calls.log" &&
		! grep -q "If-None-Match" "$stub/calls.log"'
expect "baseline: the account's entry" \
	'[[ $(jq -c ".accounts" <<<"$out") == "[{\"host\":\"github.com\",\"user\":\"me\",\"ok\":true,\"changed\":false,\"error\":null}]" ]]'
etags=$(jq -c .etags <<<"$out")

# ── Nothing new: a 304 ──
poll --since "$etags"
expect "unchanged: exit 0, nothing changed, the same ETags" \
	'[[ $rc == 0 && $(jq .changed <<<"$out") == false && $(jq -c .etags <<<"$out") == "$etags" ]]'
expect "unchanged: the call is conditional, on the ETag given" \
	'grep -qF "api --hostname github.com -i -H If-None-Match: \"e0\" $path" "$stub/calls.log"'
expect "unchanged: the 304's message is not an error" '[[ ! -s "$stub/err" ]]'

# ── Something new: a 200 with another ETag ──
echo e1 >"$stub/etag.me"
poll --since "$etags"
expect "changed: exit 0, changed, the new ETag" \
	'[[ $rc == 0 && $(jq .changed <<<"$out") == true && $(acct me) == "[true,true,null]" &&
		$(jq -r ".etags[\"github.com me\"]" <<<"$out") == "\"e1\"" ]]'
poll --since "$(jq -c .etags <<<"$out")"
expect "changed: the next poll, with the new ETag, is a 304" '[[ $rc == 0 && $(jq .changed <<<"$out") == false ]]'

# A 200 whose ETag is the one given, weak or strong: nothing changed.
touch "$stub/always200.me"
poll --since '{"github.com me": "\"e1\""}'
expect "same ETag on a 200: not changed" '[[ $rc == 0 && $(jq .changed <<<"$out") == false ]]'
poll --since '{"github.com me": "W/\"e1\""}'
expect "same ETag, weak, on a 200: not changed, kept strong" \
	'[[ $(jq .changed <<<"$out") == false && $(jq -r ".etags[\"github.com me\"]" <<<"$out") == "\"e1\"" ]]'
rm "$stub/always200.me"

# ── Several accounts: each with its own token and ETag; any change is a change ──
poll_reset
echo '{"hosts": {"ghe.example.com": [{"host": "ghe.example.com", "login": "gm", "state": "success"}],
	"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "Alt"}]}}' \
	>"$stub/auth.json"
echo 90 >"$stub/interval.gm"
poll
expect "accounts: one call each, with its token, on its host" \
	'[[ $(calls) == 3 ]] && grep -q "api --hostname ghe.example.com -i .* token=tok-gm" "$stub/calls.log" &&
		grep -q "api --hostname github.com -i .* token=tok-me" "$stub/calls.log" &&
		grep -q "api --hostname github.com -i .* token=tok-Alt" "$stub/calls.log"'
expect "accounts: in the order gh auth status lists them" \
	'[[ $(jq -c "[.accounts[].user]" <<<"$out") == "[\"gm\",\"me\",\"Alt\"]" ]]'
expect "accounts: an ETag each, the login in lowercase" \
	'[[ $(jq -c ".etags | keys" <<<"$out") == "[\"ghe.example.com gm\",\"github.com alt\",\"github.com me\"]" ]]'
expect "accounts: the longest interval GitHub asks for" '[[ $(jq .interval <<<"$out") == 90 ]]'
etags=$(jq -c .etags <<<"$out")
echo e5 >"$stub/etag.Alt"
poll --since "$etags"
expect "accounts: one account's change is the poll's" \
	'[[ $rc == 0 && $(jq .changed <<<"$out") == true && $(acct Alt) == "[true,true,null]" &&
		$(acct me) == "[true,false,null]" && $(acct gm) == "[true,false,null]" ]]'
expect "accounts: the ETag given in another case is the account's" \
	'grep -qF "If-None-Match: \"e0\" $path  token=tok-Alt" "$stub/calls.log"'

# An environment token is used where gh auth status found it, as status uses it.
poll_reset
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true, "tokenSource": "GH_TOKEN"}]}}' \
	>"$stub/auth.json"
GH_TOKEN=env-me poll
expect "environment token: used for its login" '[[ $rc == 0 ]] && grep -q "notifications.* token=env-me" "$stub/calls.log"'

# The config's accounts, then -u: those, with their stored tokens.
poll_reset
poll_config '{"accounts": [{"user": "cfg"}, {"host": "ghe.example.com", "user": "gm"}]}'
poll
expect "config accounts: read, in their order" \
	'[[ $rc == 0 && $(jq -c "[.accounts[] | [.host, .user]]" <<<"$out") == "[[\"github.com\",\"cfg\"],[\"ghe.example.com\",\"gm\"]]" ]]'
poll -u solo
expect "-u: that login only" \
	'[[ $rc == 0 && $(jq -c "[.accounts[].user]" <<<"$out") == "[\"solo\"]" && $(calls) == 1 ]] &&
		grep -q "token=tok-solo" "$stub/calls.log"'

# No gh auth status list: the active account on GH_HOST's host, without a login.
poll_reset
echo '{"hosts": {}}' >"$stub/auth.json"
poll
expect "active account: polled with gh's own token, user null, keyed by its host" \
	'[[ $rc == 0 && $(jq -c "[.accounts[] | [.host, .user, .ok]]" <<<"$out") == "[[\"github.com\",null,true]]" &&
		$(jq -c ".etags | keys" <<<"$out") == "[\"github.com \"]" ]] && grep -q "token=none" "$stub/calls.log"'

# ── Failures: the account's error, its ETag kept, the others read, exit 1 ──
poll_reset
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "pat"}]}}' \
	>"$stub/auth.json"
echo "403 Resource not accessible by personal access token" >"$stub/fail.pat"
echo e2 >"$stub/etag.me"
poll --since '{"github.com me": "\"e1\"", "github.com pat": "\"p1\""}'
expect "failure: exit 1, the JSON printed" '[[ $rc == 1 && $(jq .schema <<<"$out") == 1 ]]'
expect "failure: the account's error, as gh says it" \
	'[[ $(acct pat) == "[false,false,\"Resource not accessible by personal access token (HTTP 403)\"]" ]]'
expect "failure: the others read, their change counts" \
	'[[ $(acct me) == "[true,true,null]" && $(jq .changed <<<"$out") == true ]]'
expect "failure: its ETag kept for the next poll" '[[ $(jq -r ".etags[\"github.com pat\"]" <<<"$out") == "\"p1\"" ]]'
expect "failure: said on stderr" 'grep -q "pat on github.com.*HTTP 403" "$stub/err"'

poll_reset
touch "$stub/down.me"
poll
expect "no answer: gh's words, no ETag" \
	'[[ $rc == 1 && $(acct me) == "[false,false,\"error connecting to github.com\"]" &&
		$(jq -c .etags <<<"$out") == "{}" ]]'
expect "no answer: the default interval" '[[ $(jq .interval <<<"$out") == 60 ]]'

poll_reset
touch "$stub/noetag.me"
poll
expect "no ETag in a 200: an error (nothing to compare the next poll with)" \
	'[[ $rc == 1 && $(acct me) == "[false,false,\"GitHub answered without an ETag\"]" ]]'

poll_reset
echo none >"$stub/interval.me"
poll
expect "no X-Poll-Interval: 60" '[[ $rc == 0 && $(jq .interval <<<"$out") == 60 ]]'
echo 5 >"$stub/interval.me"
poll
expect "a shorter X-Poll-Interval: GitHub's" '[[ $rc == 0 && $(jq .interval <<<"$out") == 5 ]]'

poll_reset
touch "$stub/notoken.ghost"
poll -u ghost
expect "no stored login: the account's error, no notifications call" \
	'[[ $rc == 1 && $(acct ghost) == "[false,false,\"no stored gh login for '\''ghost'\'' on github.com (gh auth login)\"]" &&
		$(calls) == 0 ]]'

# ── Options ──
poll_reset
poll --since '[1]'
expect "--since: not an object of strings, refused before any call" \
	'[[ $rc == 1 && -z $out ]] && grep -q "since" "$stub/err" && [[ ! -s "$stub/calls.log" ]]'
poll --since
expect "--since: needs its value" '[[ $rc == 1 ]] && grep -q "since" "$stub/err"'
poll --bogus
expect "unknown option: refused" '[[ $rc == 1 ]] && grep -q "Unknown option for poll: --bogus" "$stub/err"'
poll --help
expect "--help: the usage" '[[ $rc == 0 && $out == "Usage: gh pr-review poll"* ]]'

# ── Read-only: nothing written, no lock ──
poll_reset
rm -rf "$stub/state"
poll
expect "read-only: no state folder made" '[[ $rc == 0 && ! -e "$stub/state" ]]'

# ── The accounts: the last status run's, from its cache, without gh auth status's network checks ──
poll_reset
poll_cache '[{"host": "github.com", "me": "me", "source": "stored"},
	{"host": "ghe.example.com", "me": "gm", "source": "stored"}, {"host": "github.com", "me": "amb", "source": "ambient"}]'
poll
expect "cache: its accounts, in its order; the active one without a login" \
	'[[ $rc == 0 && $(jq -c "[.accounts[] | [.host, .user]]" <<<"$out") == "[[\"github.com\",\"me\"],[\"ghe.example.com\",\"gm\"],[\"github.com\",null]]" ]]'
expect "cache: no gh auth status; the stored tokens read locally; one notifications call each, nothing else" \
	'! grep -q "auth status" "$stub/calls.log" && [[ $(calls) == 3 && $(wc -l <"$stub/calls.log") -eq 5 ]] &&
		grep -q "notifications.* token=tok-gm" "$stub/calls.log" && grep -q "notifications.* token=none" "$stub/calls.log"'
etags=$(jq -c .etags <<<"$out")
poll --since "$etags"
expect "cache: a second, unchanged poll: the same calls, all 304s" \
	'[[ $rc == 0 && $(jq .changed <<<"$out") == false && $(wc -l <"$stub/calls.log") -eq 5 ]] &&
		! grep -q "auth status" "$stub/calls.log"'
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true, "tokenSource": "GH_TOKEN"}]}}' \
	>"$stub/auth.json"
poll_cache '[{"host": "github.com", "me": "me", "source": "GH_TOKEN"}]'
GH_TOKEN=env-me poll
expect "cache: an environment token where status found it" \
	'[[ $rc == 0 ]] && grep -q "notifications.* token=env-me" "$stub/calls.log" && ! grep -q "auth status" "$stub/calls.log"'
rm "$stub/auth.json"
poll_config '{"accounts": [{"user": "cfg"}]}'
poll
expect "cache: the config's accounts come first" '[[ $(jq -c "[.accounts[].user]" <<<"$out") == "[\"cfg\"]" ]]'
rm "$stub/config/gh-pr-review/config.json"
poll -u solo
expect "cache: -u comes first" '[[ $(jq -c "[.accounts[].user]" <<<"$out") == "[\"solo\"]" ]]'
echo '{"schema": 2, "accounts": []}' >"$stub/state/status-cache.json"
poll
expect "cache of another schema: gh auth status" '[[ $rc == 0 ]] && grep -q "auth status" "$stub/calls.log"'
echo 'not json' >"$stub/state/status-cache.json"
poll
expect "corrupt cache: gh auth status" '[[ $rc == 0 ]] && grep -q "auth status" "$stub/calls.log"'
poll_cache '[]'
poll
expect "a cache without accounts: gh auth status" '[[ $rc == 0 ]] && grep -q "auth status" "$stub/calls.log"'

# ── Each account on its own, at once, within --timeout ──
poll_reset
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "slow"}]}}' \
	>"$stub/auth.json"
poll
etags=$(jq -c .etags <<<"$out")
echo e1 >"$stub/etag.me"
echo 30 >"$stub/sleep.slow"
: >"$stub/pids.log"
start=$SECONDS
poll --since "$etags" --timeout 2
took=$((SECONDS - start))
expect "timeout: the answered account's change stands" \
	'[[ $rc == 1 && $(jq .changed <<<"$out") == true && $(acct me) == "[true,true,null]" ]]'
expect "timeout: the account that did not answer: its error, its ETag kept" \
	'[[ $(acct slow) == "[false,false,\"no answer in 2 s\"]" &&
		$(jq -r ".etags[\"github.com slow\"]" <<<"$out") == "\"e0\"" ]]'
expect "timeout: within the deadline, not the call's 30 s" '[[ $took -lt 8 ]]'
sleep 0.5
alive=0
while read -r p; do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done <"$stub/pids.log"
expect "timeout: the call is stopped, nothing left running" '[[ $alive == 0 ]]'
rm "$stub/sleep.slow"
echo 2 >"$stub/sleep.me"
echo 2 >"$stub/sleep.slow"
start=$SECONDS
poll --timeout 10
took=$((SECONDS - start))
expect "at once: two accounts that take 2 s each take about 2 s" '[[ $rc == 0 && $took -lt 4 ]]'
poll --timeout 0
expect "--timeout: a number of seconds, 1 or more" '[[ $rc == 1 && -z $out ]] && grep -q "timeout" "$stub/err"'
poll --timeout x
expect "--timeout: not a number, refused" '[[ $rc == 1 && -z $out ]]'

# ── An account the last poll had and this one does not read: said, its ETag kept ──
poll_reset
poll --since '{"github.com me": "\"e0\"", "github.com gone": "\"g1\""}'
expect "gone: its error, its ETag kept, exit 1" \
	'[[ $rc == 1 && $(jq -c "[.accounts[] | select(.user == \"gone\") | .ok]" <<<"$out") == "[false]" &&
		$(jq -r ".accounts[] | select(.user == \"gone\") | .error" <<<"$out") == "not among the accounts read now"* &&
		$(jq -r ".etags[\"github.com gone\"]" <<<"$out") == "\"g1\"" ]]'
expect "gone: never polled" '! grep -q "token=tok-gone" "$stub/calls.log" && [[ $(calls) == 1 ]]'
poll -u me --since '{"github.com me": "\"e0\"", "github.com other": "\"o1\""}'
expect "gone with -u: the others are not this run's: kept, not an error" \
	'[[ $rc == 0 && $(jq -r ".etags[\"github.com other\"]" <<<"$out") == "\"o1\"" &&
		$(jq -c "[.accounts[].user]" <<<"$out") == "[\"me\"]" ]]'

# ── An ETag is opaque: one with a colon is whole ──
poll_reset
echo "node:a" >"$stub/etag.me"
poll
expect "colon: the ETag whole" '[[ $(jq -r ".etags[\"github.com me\"]" <<<"$out") == "\"node:a\"" ]]'
echo "node:b" >"$stub/etag.me"
poll --since "$(jq -c .etags <<<"$out")"
expect "colon: another value is a change" '[[ $rc == 0 && $(jq .changed <<<"$out") == true ]]'

# ── Every phase within the deadline: a token lookup that stalls, and the accounts' discovery ──
alive_pids() { # the stub's processes from pids.log still running
	local p n=0
	while read -r p; do kill -0 "$p" 2>/dev/null && n=$((n + 1)); done <"$stub/pids.log"
	echo "$n"
}
poll_reset
: >"$stub/pids.log"
poll_cache '[{"host": "github.com", "me": "me", "source": "stored"}, {"host": "github.com", "me": "slow", "source": "stored"}]'
echo e1 >"$stub/etag.me"
echo 30 >"$stub/tokensleep.slow"
start=$SECONDS
poll --since '{"github.com me": "\"e0\"", "github.com slow": "\"s0\""}' --timeout 1
took=$((SECONDS - start))
expect "token lookup stalls: the poll ends at its deadline, not the lookup's 30 s" '[[ $took -lt 5 ]]'
expect "token lookup stalls: the healthy account's change stands; the other's error, its ETag kept" \
	'[[ $rc == 1 && $(jq .changed <<<"$out") == true && $(acct me) == "[true,true,null]" &&
		$(acct slow) == "[false,false,\"no answer in 1 s\"]" && $(jq -r ".etags[\"github.com slow\"]" <<<"$out") == "\"s0\"" ]]'
poll_reset
: >"$stub/pids.log"
echo 30 >"$stub/authsleep"
start=$SECONDS
poll --timeout 1
took=$((SECONDS - start))
expect "discovery stalls (no cache): the poll fails at its deadline, says why" \
	'[[ $rc == 1 && -z $out && $took -lt 5 ]] && grep -q "could not list the accounts in 1 s" "$stub/err"'
sleep 0.5
expect "discovery stalls: gh auth status is stopped" '[[ $(alive_pids) == 0 ]]'

# ── A short deadline is the whole of it: an answer in 0.4 s is in time for --timeout 1 ──
poll_reset
echo 0.4 >"$stub/sleep.me"
late=0
for k in 1 2 3 4 5 6; do
	poll --timeout 1
	[[ $rc == 0 ]] || late=$((late + 1))
done
expect "sub-second: six polls that answer in 0.4 s, none late for --timeout 1" '[[ $late == 0 ]]'
poll --timeout 08
expect "--timeout 08: eight seconds, in base 10" '[[ $rc == 0 ]]'

# ── An empty accounts list in the config is no list: the cache's ──
poll_reset
poll_cache '[{"host": "github.com", "me": "me", "source": "stored"}]'
poll_config '{"accounts": []}'
poll
expect "accounts []: the cache, no gh auth status" \
	'[[ $rc == 0 && $(jq -c "[.accounts[].user]" <<<"$out") == "[\"me\"]" ]] && ! grep -q "auth status" "$stub/calls.log"'

# ── An environment or gh's own token goes only where the current context sends it ──
poll_reset
poll_cache '[{"host": "old.example.com", "me": "om", "source": "GH_ENTERPRISE_TOKEN"},
	{"host": "github.com", "me": "me", "source": "stored"}]'
host=new.example.com GH_ENTERPRISE_TOKEN=env-new poll --since '{"old.example.com om": "\"o1\""}'
expect "context switch: the cached host GH_HOST no longer names gets no token, and is said" \
	'[[ $rc == 1 && $(acct om) == "[false,false,\"the token of GH_ENTERPRISE_TOKEN is not for old.example.com now (GH_HOST, gh'\''s logins): gh pr-review status reads the accounts again\"]" ]] &&
		! grep -q "api --hostname old.example.com" "$stub/calls.log"'
expect "context switch: its ETag kept, the other account polled" \
	'[[ $(jq -r ".etags[\"old.example.com om\"]" <<<"$out") == "\"o1\"" && $(acct me) == "[true,false,null]" ]]'
expect "context switch: the login is looked up in gh's config, no token read for it" \
	'grep -q "^config get --host old.example.com user " "$stub/calls.log" &&
		! grep -q "^auth token --hostname old.example.com " "$stub/calls.log"'
host=old.example.com GH_ENTERPRISE_TOKEN=env-om poll
expect "context: GH_HOST names the host: its token" \
	'[[ $rc == 0 ]] && grep -q "api --hostname old.example.com .* token=env-om" "$stub/calls.log"'
echo om >"$stub/login.old.example.com"
host=new.example.com GH_ENTERPRISE_TOKEN=env-om poll
expect "context: gh stores a login for the host: its token" \
	'[[ $rc == 0 ]] && grep -q "api --hostname old.example.com .* token=env-om" "$stub/calls.log"'
poll_reset
poll_cache '[{"host": "github.com", "me": "me", "source": "GH_TOKEN"}]'
host=ghe.example.com GH_TOKEN=env-me poll
expect "context: GH_TOKEN on github.com, whatever GH_HOST" \
	'[[ $rc == 0 ]] && grep -q "api --hostname github.com .* token=env-me" "$stub/calls.log" &&
		! grep -q "auth token --hostname" "$stub/calls.log"'
poll_cache '[{"host": "ghe.example.com", "me": "x", "source": "ambient"}]'
poll
expect "context: gh's own token for a host neither GH_HOST nor gh's logins name: refused" \
	'[[ $rc == 1 && $(jq -r ".accounts[0].error" <<<"$out") == "gh'\''s own token is not for ghe.example.com now"* ]] &&
		! grep -q "api --hostname ghe.example.com" "$stub/calls.log"'
host=ghe.example.com poll
expect "context: gh's own token for the host GH_HOST names" \
	'[[ $rc == 0 ]] && grep -q "api --hostname ghe.example.com .* token=none" "$stub/calls.log"'

# ── A token the keyring keeps for a host the current gh config has no login for is not the context's ──
poll_reset
poll_cache '[{"host": "old.example.com", "me": "om", "source": "GH_ENTERPRISE_TOKEN"}]'
touch "$stub/keyring.old.example.com"
host=new.example.com GH_ENTERPRISE_TOKEN=env-new poll
expect "keyring only: no login in the current config, so no token goes to the host" \
	'[[ $rc == 1 && $(acct om) == "[false,false,\"the token of GH_ENTERPRISE_TOKEN is not for old.example.com now (GH_HOST, gh'\''s logins): gh pr-review status reads the accounts again\"]" ]] &&
		! grep -q "api --hostname old.example.com" "$stub/calls.log"'

# ── A discovery that fails says why, at once ──
poll_reset
poll_config '{"accounts": "me"}'
start=$SECONDS
poll --timeout 5
took=$((SECONDS - start))
expect "bad config: its own error, not a timeout, without waiting" \
	'[[ $rc == 1 && -z $out && $took -lt 3 ]] && grep -q "accounts must be a list" "$stub/err" &&
		! grep -q "could not list the accounts in" "$stub/err"'

# ── A process table is needed only to stop a poll that ran out of time ──
poll_reset
mkdir -p "$stub/nops"
printf '#!/bin/sh\nexit 1\n' >"$stub/nops/ps"
chmod +x "$stub/nops/ps"
PATH="$stub/nops:$PATH" poll -u healthy
expect "no ps: a poll whose accounts all answer needs none" \
	'[[ $rc == 0 && $(jq -c "[.accounts[] | [.user, .ok]]" <<<"$out") == "[[\"healthy\",true]]" ]] && [[ ! -s "$stub/err" ]]'
echo 30 >"$stub/sleep.slow"
echo e1 >"$stub/etag.me"
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "slow"}]}}' \
	>"$stub/auth.json"
start=$SECONDS
PATH="$stub/nops:$PATH" poll --since '{"github.com me": "\"e0\""}' --timeout 1
took=$((SECONDS - start))
expect "no ps: a poll that ran out of time is stopped all the same, with a warning; the others stand" \
	'[[ $rc == 1 && $took -lt 5 && $(acct me) == "[true,true,null]" && $(acct slow) == "[false,false,\"no answer in 1 s\"]" ]] &&
		grep -q "Warning: could not list the processes" "$stub/err"'

finished=true
exit "$fail"
