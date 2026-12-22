#!/usr/bin/env bash
# Checks external CLI job records (lib/jobs.sh): paths, permissions, process identity, argv quoting, preview flag,
# abort handling, and skipping when launched by the dashboard. Everything lives in a temporary HOME.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/state.sh
source "$root/lib/state.sh"
# shellcheck source=lib/jobs.sh
source "$root/lib/jobs.sh"
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap '[[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

eq() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

# shellcheck disable=SC2012 # the mode column only
mode() { ls -ld "$1" | cut -c1-10; }

tmp=$(mktemp -d)
export HOME="$tmp/home"
unset XDG_STATE_HOME GH_PR_REVIEW_STATE GH_PR_REVIEW_JOB_ID PREVIEW_ID

# ── job_proc_id ──
proc=$(job_proc_id "$$")
pgid=${proc%%$'\t'*}
start=${proc#*$'\t'}
eq "job_proc_id: pgid is numeric" "$([[ "$pgid" =~ ^[0-9]+$ ]] && echo yes || echo no)" yes
eq "job_proc_id: lstart is non-empty and single-spaced" \
	"$([[ -n "$start" && "$start" != *"  "* ]] && echo yes || echo no)" yes

# ── job_start / job_log / job_mark_preview / job_finish ──
export GH_PR_REVIEW_STATE="$tmp/state"
umask 022
pr_dir="$tmp/state/github.com/o/r/42"
mkdir -p "$pr_dir"
job_start preview "github.com/o/r#42" "https://github.com/o/r/pull/42" "me" "$pr_dir" \
	gh pr-review "https://github.com/o/r/pull/42" --no-post -y --model "p/m"
id=$EXTERNAL_JOB_ID
eq "job_start: id matches <unix>-<pid>-<seq>" "$([[ "$id" =~ ^[0-9]+-[0-9]+-[0-9]+$ ]] && echo yes || echo no)" yes
eq "job_start: jobs dir is 0700" "$(mode "$tmp/state/jobs")" "drwx------"
eq "job_start: record and log are 0600" \
	"$(mode "$tmp/state/jobs/$id.json") $(mode "$tmp/state/jobs/$id.log")" "-rw------- -rw-------"
eq "job_start: record fields and option-like argv preserved" \
	"$(jq -c '{id, kind, pr, url, account, login, argv, external, stop_requested, notified}' "$tmp/state/jobs/$id.json")" \
	"{\"id\":\"$id\",\"kind\":\"preview\",\"pr\":\"github.com/o/r#42\",\"url\":\"https://github.com/o/r/pull/42\",\"account\":\"me\",\"login\":\"me\",\"argv\":[\"gh\",\"pr-review\",\"https://github.com/o/r/pull/42\",\"--no-post\",\"-y\",\"--model\",\"p/m\"],\"external\":true,\"stop_requested\":false,\"notified\":false}"

job_log "Running code review..."
job_mark_preview
eq "job_mark_preview: sets has_preview true" "$(jq -r .has_preview "$tmp/state/jobs/$id.json")" true
job_finish 0 "$pr_dir/preview-job-$id" false false
eq "job_finish: clears EXTERNAL_JOB_ID" "$EXTERNAL_JOB_ID" ""
eq "job_finish: exit code written with 0600" \
	"$(cat "$tmp/state/jobs/$id.exit") $(mode "$tmp/state/jobs/$id.exit")" "0 -rw-------"
eq "job_finish: log contains milestones and session path" \
	"$(cat "$tmp/state/jobs/$id.log")" "$(printf 'Running code review...\nSession: %s' "$pr_dir/preview-job-$id")"

# ── collision avoidance ──
id2=$(job_new_id "$tmp/state/jobs" "$pr_dir")
eq "job_new_id: avoids existing job ID" "$([[ "$id2" != "$id" ]] && echo yes || echo no)" yes

# ── interactive abort ──
job_start round "github.com/o/r#43" "https://github.com/o/r/pull/43" "me" "$pr_dir" gh pr-review 43
aid=$EXTERNAL_JOB_ID
job_finish 0 "$pr_dir/run-1" true false
eq "job_finish aborted: marks stop_requested and exits 130" \
	"$(jq -r .stop_requested "$tmp/state/jobs/$aid.json") $(cat "$tmp/state/jobs/$aid.exit")" "true 130"

# ── empty unposted round ──
job_start round "github.com/o/r#44" "https://github.com/o/r/pull/44" "me" "$pr_dir" gh pr-review 44
eid=$EXTERNAL_JOB_ID
job_finish 0 "$pr_dir/run-2" false true
eq "job_finish empty-unposted: writes exit 1 instead of 0" "$(cat "$tmp/state/jobs/$eid.exit")" "1"

# ── skipped when launched by dashboard or --preview-id ──
GH_PR_REVIEW_JOB_ID="100-1-1" job_start round "github.com/o/r#45" "https://github.com/o/r/pull/45" "me" "$pr_dir" gh pr-review 45
eq "job_start: skipped when GH_PR_REVIEW_JOB_ID is set" "$EXTERNAL_JOB_ID" ""
PREVIEW_ID="100-1-2" job_start preview "github.com/o/r#45" "https://github.com/o/r/pull/45" "me" "$pr_dir" gh pr-review 45 --no-post
eq "job_start: skipped when PREVIEW_ID is set" "$EXTERNAL_JOB_ID" ""

rm -rf "$tmp"
finished=true
exit "$fail"
