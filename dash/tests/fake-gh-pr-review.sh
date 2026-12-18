#!/bin/sh
# A fake gh with a fake pr-review extension for the dashboard's job tests (tests/jobs.rs). Each test copies it into a
# folder of its own, as `gh` (run as `<folder>/gh pr-review …`), which holds what it answers:
#   status.json         what `status --json [--cached] [--all]` prints
#   no-cache            when present, `status --cached` fails as it does without a status cache
#   status-after.json   becomes status.json when a job exits 0 (a round posted), @NOW@ in it the time then
#   check.json          what `<PR> --check --json` prints; check.code its exit code (default 0)
# A notice job (`notice <PR-URL> -u <login> -y --revision <revision>`) is a job like a round's, which posts no round.
#   job.sleep           how long a job runs (default 0); job.code its exit code (default 0)
#   with-child          when present, a job starts a background child too (its PID in child.pid)
#   ignore-term         when present, a job and its child ignore SIGTERM: only SIGKILL stops them
#   active.<host>       the login gh uses on <host> without -u: a job without -u posts as it
#   nologin.<login>     gh stores no login <login>: `-u <login>` fails as use_gh_user does
#   inbox.json          what `shepherd inbox --json` prints (default: no proposals)
#   inbox-after.json    becomes inbox.json when a shepherd job (`shepherd --pr <URL> …`) exits 0, @NOW@ in it the time
#   shepherd.out        what `shepherd approve|reject …` prints; shepherd.err its stderr, shepherd.code its exit code
#   poll.json           what `poll --since <etags>` prints (default: nothing changed, no account)
# `--default-model` prints a model, as the dashboard reads it at start.
# Every pr-review call is logged in calls, one per line, but a poll (the dashboard's own clock makes it): in polls. A
# job writes its PID in job.pid, and the account it runs as (its -u, else active.<host>) in posted-as.
d=$(dirname "$0")
notice=
[ "$1" = pr-review ] && shift
case "$1" in
poll)
	echo "$*" >>"$d/polls"
	cat "$d/poll.json" 2>/dev/null || echo '{"schema":1,"changed":false,"interval":60,"etags":{},"accounts":[]}'
	exit 0
	;;
esac
echo "$*" >>"$d/calls"
case "$1" in
preview)
	if [ "$#" -eq 3 ]; then
		cat "$d/saved-preview.json"
		exit $?
	fi
	shift # publish job; the PR URL is next
	;;
notice)
	notice=1
	shift # the PR URL is next
	;;
status)
	case " $* " in
	*" --cached "*)
		if [ -f "$d/no-cache" ]; then
			echo "Error: no status result yet: $d/status-cache.json (run gh pr-review status)" >&2
			exit 1
		fi
		;;
	esac
	cat "$d/status.json"
	exit 0
	;;
show)
	key=$(echo "$2" | sed 's#^https://##; s#/pull/#\##')
	printf '{"schema":1,"key":"%s","rounds":[]}\n' "$key"
	exit 0
	;;
--default-model)
	echo github-copilot/gpt-5.6-sol
	exit 0
	;;
shepherd)
	case "$2" in
	inbox)
		cat "$d/inbox.json" 2>/dev/null || echo '{"schema":1,"generated_at":null,"proposals":[]}'
		exit 0
		;;
	approve | reject | edit)
		cat "$d/shepherd.out" 2>/dev/null
		cat "$d/shepherd.err" >&2 2>/dev/null
		exit "$(cat "$d/shepherd.code" 2>/dev/null || echo 0)"
		;;
	esac
	# A shepherd job: shepherd --pr <URL> -u <login> [--model <id>]. Its PR's host, as a round's.
	shift
	shift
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
case "$notice $* " in
*" --no-post "* | 1*) ;;
*)
	if [ "$code" = 0 ] && [ -f "$d/status-after.json" ]; then
		sed "s/@NOW@/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" "$d/status-after.json" >"$d/status.json"
	fi
	;;
esac
if [ "$code" = 0 ] && [ -f "$d/inbox-after.json" ]; then
	sed "s/@NOW@/$(date -u +%Y-%m-%dT%H:%M:%SZ)/g" "$d/inbox-after.json" >"$d/inbox.json"
fi
echo "done: exit $code"
exit "$code"
