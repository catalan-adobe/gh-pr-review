#!/bin/sh
# A fake gh with a fake pr-review extension for the dashboard's job tests (tests/jobs.rs). Each test copies it into a
# folder of its own, as `gh` (run as `<folder>/gh pr-review …`), which holds what it answers:
#   status.json         what `status --json [--cached]` prints
#   status-after.json   becomes status.json when a job exits 0 (a round posted), @NOW@ in it the time then
#   check.json          what `<PR> --check --json` prints; check.code its exit code (default 0)
#   job.sleep           how long a job runs (default 0); job.code its exit code (default 0)
#   with-child          when present, a job starts a background child too (its PID in child.pid)
#   ignore-term         when present, a job and its child ignore SIGTERM: only SIGKILL stops them
#   active.<host>       the login gh uses on <host> without -u (`gh api user --hostname <host>`); none: it fails
#   nologin.<login>     gh stores no login <login>: `-u <login>` fails as use_gh_user does
# Every pr-review call is logged in calls, one per line; a job writes its PID in job.pid, and the account it runs as
# (its -u, else active.<host>) in posted-as.
d=$(dirname "$0")
if [ "$1" = api ]; then
	# gh api user --hostname <host> --jq .login
	cat "$d/active.$4" 2>/dev/null || {
		echo "HTTP 401: Bad credentials (https://$4/api/v3/user)" >&2
		exit 1
	}
	exit 0
fi
[ "$1" = pr-review ] && shift
echo "$*" >>"$d/calls"
case "$1" in
status)
	cat "$d/status.json"
	exit 0
	;;
show)
	key=$(echo "$2" | sed 's#^https://##; s#/pull/#\##')
	printf '{"schema":1,"key":"%s","rounds":[]}\n' "$key"
	exit 0
	;;
esac
host=$(echo "$1" | sed 's#^https://##; s#/.*##')
login=
prev=
for a in "$@"; do
	[ "$prev" = -u ] && login=$a
	prev=$a
done
if [ -n "$login" ] && [ -f "$d/nologin.$login" ]; then
	echo "Error: no gh login for '$login' on $host — see: gh auth status" >&2
	exit 1
fi
case " $* " in
*" --check "*)
	cat "$d/check.json"
	exit "$(cat "$d/check.code" 2>/dev/null || echo 0)"
	;;
esac
# A job: <PR-URL> -y [options].
echo $$ >"$d/job.pid"
[ -n "$login" ] || login=$(cat "$d/active.$host" 2>/dev/null)
echo "$login" >>"$d/posted-as"
[ -f "$d/ignore-term" ] && trap '' TERM
echo "Reviewing $1"
if [ -f "$d/with-child" ]; then
	sleep 30 &
	echo $! >"$d/child.pid"
fi
echo "reading the diff"
sleep "$(cat "$d/job.sleep" 2>/dev/null || echo 0)"
code=$(cat "$d/job.code" 2>/dev/null || echo 0)
if [ "$code" = 0 ] && [ -f "$d/status-after.json" ]; then
	sed "s/@NOW@/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" "$d/status-after.json" >"$d/status.json"
fi
echo "done: exit $code"
exit "$code"
