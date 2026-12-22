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

# ── redacts --instructions in recorded argv ──
job_start preview "github.com/o/r#45" "https://github.com/o/r/pull/45" "me" "$pr_dir" \
	gh pr-review "https://github.com/o/r/pull/45" --instructions "top secret notes" --no-post
rid=$EXTERNAL_JOB_ID
eq "job_start: redacts argument following --instructions" \
	"$(jq -c .argv "$tmp/state/jobs/$rid.json")" \
	'["gh","pr-review","https://github.com/o/r/pull/45","--instructions","<redacted>","--no-post"]'
job_finish 0 "$pr_dir/preview-job-$rid" false false

job_start preview "github.com/o/r#45" "https://github.com/o/r/pull/45" "me" "$pr_dir" \
	gh pr-review 45 --instructions=inline-secret --no-post
rid2=$EXTERNAL_JOB_ID
eq "job_start: redacts --instructions=value form" \
	"$(jq -c .argv "$tmp/state/jobs/$rid2.json")" \
	'["gh","pr-review","45","--instructions=<redacted>","--no-post"]'
job_finish 0 "$pr_dir/preview-job-$rid2" false false

# ── warns on stderr when final metadata or exit-file writes fail, without changing exit status ──
# Block temp-file paths with directories (EISDIR) so the test works deterministically even when run as root.
job_start preview "github.com/o/r#46" "https://github.com/o/r/pull/46" "me" "$pr_dir" gh pr-review 46 --no-post
wid=$EXTERNAL_JOB_ID
mkdir "$tmp/state/jobs/.$wid.json.$$.tmp" "$tmp/state/jobs/$wid.exit.tmp"
warn_out=$(
	job_mark_preview 2>&1
	job_finish 0 "$pr_dir/preview-job-$wid" false false 2>&1
) && wrc=0 || wrc=$?
rmdir "$tmp/state/jobs/.$wid.json.$$.tmp" "$tmp/state/jobs/$wid.exit.tmp"
eq "job_mark_preview/job_finish write failure: keeps exit 0 and warns with id and paths" \
	"$([[ $wrc == 0 && "$warn_out" == *"$wid"* && "$warn_out" == *"$wid.json"* && "$warn_out" == *"$wid.exit"* ]] && echo yes || echo no)" \
	yes

# ── skipped when launched by dashboard or --preview-id ──
GH_PR_REVIEW_JOB_ID="100-1-1" job_start round "github.com/o/r#47" "https://github.com/o/r/pull/47" "me" "$pr_dir" gh pr-review 47
eq "job_start: skipped when GH_PR_REVIEW_JOB_ID is set" "$EXTERNAL_JOB_ID" ""
PREVIEW_ID="100-1-2" job_start preview "github.com/o/r#47" "https://github.com/o/r/pull/47" "me" "$pr_dir" gh pr-review 47 --no-post
eq "job_start: skipped when PREVIEW_ID is set" "$EXTERNAL_JOB_ID" ""

# ── job_descendants fallback when ps fails ──
sleep 10 &
desc_child=$!
fail_ps_bin="$tmp/fail-ps"
mkdir -p "$fail_ps_bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$fail_ps_bin/ps"
chmod +x "$fail_ps_bin/ps"
desc_found=$(PATH="$fail_ps_bin:$PATH" job_descendants "$$") && desc_rc=0 || desc_rc=$?
kill -KILL "$desc_child" 2>/dev/null || true
wait "$desc_child" 2>/dev/null || true
eq "job_descendants: falls back when ps fails and finds child PID" \
	"$([[ $desc_rc == 0 && $'\n'"$desc_found"$'\n' == *$'\n'"$desc_child"$'\n'* ]] && echo yes || echo no)" \
	yes
# When `ps` succeeds but `awk` fails, `job_descendants` must not return an empty success — it falls back to `pgrep`.
sleep 10 &
awk_child=$!
fail_awk_bin="$tmp/fail-awk"
mkdir -p "$fail_awk_bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$fail_awk_bin/awk"
chmod +x "$fail_awk_bin/awk"
if command -v pgrep >/dev/null 2>&1; then
	awk_found=$(PATH="$fail_awk_bin:$PATH" job_descendants "$$") && awk_rc=0 || awk_rc=$?
	eq "job_descendants: falls back to pgrep when awk fails" \
		"$([[ $awk_rc == 0 && $'\n'"$awk_found"$'\n' == *$'\n'"$awk_child"$'\n'* ]] && echo yes || echo no)" \
		yes
fi
printf '#!/usr/bin/env bash\nexit 2\n' >"$fail_awk_bin/pgrep"
chmod +x "$fail_awk_bin/pgrep"
PATH="$fail_awk_bin:$PATH" job_descendants "$$" >/dev/null 2>&1 && awk_all_fail_rc=0 || awk_all_fail_rc=$?
kill -KILL "$awk_child" 2>/dev/null || true
wait "$awk_child" 2>/dev/null || true
eq "job_descendants: returns non-zero when awk and pgrep both fail" \
	"$([[ $awk_all_fail_rc -ne 0 ]] && echo yes || echo no)" \
	yes
if [[ ! -r /proc/$$/stat ]]; then
	printf '#!/usr/bin/env bash\nexit 2\n' >"$fail_ps_bin/pgrep"
	chmod +x "$fail_ps_bin/pgrep"
	PATH="$fail_ps_bin:$PATH" job_descendants "$$" >/dev/null 2>&1 && all_fail_rc=0 || all_fail_rc=$?
	eq "job_descendants: returns non-zero when ps and pgrep both fail without /proc" \
		"$([[ $all_fail_rc -ne 0 ]] && echo yes || echo no)" \
		yes
fi

rm -rf "$tmp"
finished=true
exit "$fail"
