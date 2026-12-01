#!/bin/sh
# A fake gh-pr-review for the dashboard's job tests (tests/jobs.rs). Each test copies it into a folder of its own,
# which holds what it answers:
#   status.json         what `status --json [--cached]` prints
#   status-after.json   becomes status.json when a job exits 0 (a round posted), @NOW@ in it the time then
#   check.json          what `<PR> --check --json` prints; check.code its exit code (default 0)
#   job.sleep           how long a job runs (default 0); job.code its exit code (default 0)
#   with-child          when present, a job starts a background child too (its PID in child.pid)
# Every call is logged in calls, one per line; a job writes its PID in job.pid.
d=$(dirname "$0")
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
case " $* " in
*" --check "*)
	cat "$d/check.json"
	exit "$(cat "$d/check.code" 2>/dev/null || echo 0)"
	;;
esac
# A job: <PR-URL> -y [options].
echo $$ >"$d/job.pid"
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
