#!/usr/bin/env bash
# External CLI job records in `<state>/jobs/`: the same `<id>.json`, `<id>.log` and `<id>.exit` files the terminal
# dashboard's launcher writes (`dash/src/launcher.rs`), so runs started outside the dashboard show up there, count
# toward its limits and refresh it when they finish. Functions only; Bash 3.2 compatible.

# The jobs folder inside the CLI's state root (`dash/src/main.rs`: `root.join("jobs")`).
jobs_dir() {
	echo "$(state_root)/jobs"
}

# Prints `<pgid><TAB><lstart>` for <pid> (default: this shell), in UTC and the C locale with runs of whitespace
# collapsed to one space — the exact format `launcher::identify` in `dash/src/launcher.rs` checks against `ps`.
# Fails (1) when `ps` can't read the process.
job_proc_id() { # [<pid>]
	local pid=${1:-$$} out
	out=$(LC_ALL=C TZ=UTC0 ps -o pgid= -o lstart= -p "$pid" 2>/dev/null) || return 1
	awk 'NF >= 2 {
		pgid = $1
		sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
		gsub(/[[:space:]]+/, " ")
		sub(/[[:space:]]+$/, "")
		if (pgid ~ /^[0-9]+$/ && $0 != "") { printf "%s\t%s\n", pgid, $0; ok = 1; exit }
	}
	END { exit(ok ? 0 : 1) }' <<<"$out"
}

_job_descendants_awk() { # <root> (reads "pid ppid" lines on stdin)
	awk -v root="$1" '{ up[$1] = $2 }
		END { seen[root] = 1; more = 1
			while (more) { more = 0; for (p in up) if (!(p in seen) && (up[p] in seen)) { seen[p] = 1; more = 1 } }
			for (p in seen) if (p != root) print p }'
}

# Prints the PIDs of the processes under <pid>, one per line: its children, theirs, and so on.
# Tries `ps`, then Linux `/proc`, then `pgrep -P`, so detached subprocesses are still found when `ps` fails;
# returns non-zero when no method can inspect processes.
job_descendants() { # <pid>
	local root=$1 out res
	if out=$(ps -A -o pid= -o ppid= 2>/dev/null) && [[ -n "$out" ]] &&
		res=$(_job_descendants_awk "$root" <<<"$out"); then
		[[ -z "$res" ]] || printf '%s\n' "$res"
		return 0
	fi
	if [[ -r /proc/$$/stat ]]; then
		local f line rest pid ppid
		out=""
		for f in /proc/[0-9]*/stat; do
			[[ -r "$f" ]] || continue
			IFS= read -r line <"$f" 2>/dev/null || continue
			pid=${f#/proc/}
			pid=${pid%/stat}
			rest=${line##*)}
			read -r _ ppid _ <<<"$rest"
			[[ -n "$ppid" ]] && out+="$pid $ppid"$'\n'
		done
		if [[ -n "$out" ]] && res=$(_job_descendants_awk "$root" <<<"$out"); then
			[[ -z "$res" ]] || printf '%s\n' "$res"
			return 0
		fi
	fi
	if command -v pgrep >/dev/null 2>&1; then
		local -a queue=("$root")
		local seen=" $root " idx=0 cur kids k rc
		while [[ $idx -lt ${#queue[@]} ]]; do
			cur=${queue[$idx]}
			idx=$((idx + 1))
			rc=0
			kids=$(pgrep -P "$cur" 2>/dev/null) || rc=$?
			[[ $rc -le 1 ]] || return "$rc"
			for k in $kids; do
				case "$seen" in
				*" $k "*) continue ;;
				esac
				seen+="$k "
				queue+=("$k")
				printf '%s\n' "$k"
			done
		done
		return 0
	fi
	return 1
}

# Allocates a free job ID `<unix>-<pid>-<seq>` matching both `launcher::valid_id` and `preview_id_valid`.
job_new_id() { # <jobs-dir> [<pr-state-dir>]
	local dir=$1 pr_dir=${2:-} now seq=1 id
	now=$(date +%s)
	while :; do
		id="${now}-$$-${seq}"
		if [[ ! -e "$dir/$id.json" && ! -e "$dir/$id.log" && ! -e "$dir/$id.exit" ]] &&
			[[ -z "$pr_dir" || (! -e "$pr_dir/run-job-$id" && ! -e "$pr_dir/preview-job-$id") ]]; then
			printf '%s\n' "$id"
			return 0
		fi
		seq=$((seq + 1))
	done
}

# Atomically writes <json> to <jobs-dir>/<id>.json with mode 0600 (temp file name starts with `.` and ends with `.tmp`
# so `Store::records` never sees a partial file).
job_record_write() { # <jobs-dir> <id> <json>
	local dir=$1 id=$2 json=$3 tmp
	tmp="$dir/.${id}.json.$$.tmp"
	if ! (umask 077 && printf '%s\n' "$json" >"$tmp") 2>/dev/null || ! mv -f "$tmp" "$dir/$id.json" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		return 1
	fi
}

# Registers an external CLI run in `<state>/jobs/` when not already launched by the dashboard (`GH_PR_REVIEW_JOB_ID`
# and `--preview-id` unset). Sets EXTERNAL_JOB_ID and EXTERNAL_JOB_DIR on success; warns and continues on failure so a
# jobs-folder error never blocks a CLI review.
job_start() { # <kind: round|preview> <pr-key> <url> <login> <pr-state-dir> [<argv>...]
	local kind=$1 pr=$2 url=$3 login=$4 pr_dir=$5
	shift 5
	EXTERNAL_JOB_ID=""
	EXTERNAL_JOB_DIR=""
	[[ -z "${GH_PR_REVIEW_JOB_ID:-}" && -z "${PREVIEW_ID:-}" ]] || return 0
	local dir id now proc pgid proc_start json
	dir=$(jobs_dir)
	if ! (umask 077 && mkdir -p "$dir") 2>/dev/null || ! chmod 700 "$dir" 2>/dev/null; then
		echo "Warning: could not open the dashboard jobs folder ($dir); running untracked." >&2
		return 0
	fi
	id=$(job_new_id "$dir" "$pr_dir") || return 0
	now=$(date +%s)
	pgid=$$
	proc_start=""
	if proc=$(job_proc_id "$$"); then
		pgid=${proc%%$'\t'*}
		proc_start=${proc#*$'\t'}
	fi
	if ! (umask 077 && : >"$dir/$id.log") 2>/dev/null; then
		echo "Warning: could not create job log in $dir; running untracked." >&2
		return 0
	fi
	# Redact --instructions text so private reviewer notes are not duplicated in the job record or shown in LogView.
	local argv=() redact_next=false arg
	for arg in "$@"; do
		if [[ "$redact_next" == true ]]; then
			argv+=("<redacted>")
			redact_next=false
		elif [[ "$arg" == --instructions ]]; then
			argv+=("$arg")
			redact_next=true
		elif [[ "$arg" == --instructions=* ]]; then
			argv+=("--instructions=<redacted>")
		else
			argv+=("$arg")
		fi
	done
	# shellcheck disable=SC2016 # $id etc. are jq variables
	if ! json=$(jq -n --arg id "$id" --arg kind "$kind" --arg pr "$pr" --arg url "$url" \
		--arg login "$login" --argjson started_at "$now" --argjson pid "$$" --argjson pgid "$pgid" \
		--arg proc_start "$proc_start" '{
			id: $id,
			kind: $kind,
			pr: $pr,
			url: $url,
			account: (if $login == "" then null else $login end),
			argv: $ARGS.positional,
			started_at: $started_at,
			pid: $pid,
			pgid: $pgid,
			proc_start: (if $proc_start == "" then null else $proc_start end),
			login: (if $login == "" then null else $login end),
			stop_requested: false,
			notified: false,
			external: true
		}' --args -- ${argv[@]+"${argv[@]}"} 2>/dev/null) || ! job_record_write "$dir" "$id" "$json"; then
		rm -f "$dir/$id.log" "$dir/$id.json" 2>/dev/null || true
		echo "Warning: could not record external job in $dir; running untracked." >&2
		return 0
	fi
	EXTERNAL_JOB_ID=$id
	EXTERNAL_JOB_DIR=$dir
}

# Appends one milestone line to the external job's log without touching stdout or stderr.
job_log() { # <line>
	[[ -n "${EXTERNAL_JOB_ID:-}" && -n "${EXTERNAL_JOB_DIR:-}" ]] || return 0
	printf '%s\n' "$1" >>"$EXTERNAL_JOB_DIR/$EXTERNAL_JOB_ID.log" 2>/dev/null || true
}

# Updates the external job's `.json` record atomically with a jq filter.
job_record_update() { # <jq-filter>
	[[ -n "${EXTERNAL_JOB_ID:-}" && -n "${EXTERNAL_JOB_DIR:-}" ]] || return 0
	local file="$EXTERNAL_JOB_DIR/$EXTERNAL_JOB_ID.json" json
	[[ -f "$file" ]] || return 0
	json=$(jq "$1" "$file" 2>/dev/null) || return 1
	job_record_write "$EXTERNAL_JOB_DIR" "$EXTERNAL_JOB_ID" "$json"
}

# Marks a finished external preview job as having a publishable `preview.json` snapshot.
job_mark_preview() {
	[[ -n "${EXTERNAL_JOB_ID:-}" && -n "${EXTERNAL_JOB_DIR:-}" ]] || return 0
	if ! job_record_update '.has_preview = true'; then
		echo "Warning: could not mark external job $EXTERNAL_JOB_ID publishable in $EXTERNAL_JOB_DIR/$EXTERNAL_JOB_ID.json." >&2
	fi
}

# Records the external job's completion: updates `.json` when aborted or stopped by a signal, appends the final
# milestone to `.log`, and atomically writes `.exit` (via `.exit.tmp` + `mv`, matching `dash/src/launcher.rs`).
# Write failures warn on stderr and never alter the CLI's exit status.
job_finish() { # <rc> [<session-dir>] [<aborted: true|false>] [<empty-unposted: true|false>] [<terminated: true|false>]
	[[ -n "${EXTERNAL_JOB_ID:-}" && -n "${EXTERNAL_JOB_DIR:-}" ]] || return 0
	local rc=$1 session=${2:-} aborted=${3:-false} empty_unposted=${4:-false} terminated=${5:-false}
	local dir=$EXTERNAL_JOB_DIR id=$EXTERNAL_JOB_ID exit_code=$1 tmp file json
	EXTERNAL_JOB_ID=""
	EXTERNAL_JOB_DIR=""
	if [[ "$terminated" == true ]]; then
		[[ "$exit_code" != 0 ]] || exit_code=143
		job_log_at "$dir" "$id" "Stopped (exit $exit_code)."
		file="$dir/$id.json"
		if [[ -f "$file" ]]; then
			if ! json=$(jq '.stop_requested = true' "$file" 2>/dev/null) || ! job_record_write "$dir" "$id" "$json"; then
				echo "Warning: could not update external job $id in $file." >&2
			fi
		fi
	elif [[ "$aborted" == true ]]; then
		job_log_at "$dir" "$id" "Aborted — review not posted."
		file="$dir/$id.json"
		if [[ -f "$file" ]]; then
			if ! json=$(jq '.stop_requested = true' "$file" 2>/dev/null) || ! job_record_write "$dir" "$id" "$json"; then
				echo "Warning: could not update external job $id in $file." >&2
			fi
		fi
		exit_code=130
	elif [[ "$empty_unposted" == true && "$rc" == 0 ]]; then
		job_log_at "$dir" "$id" "Review is empty; nothing was posted."
		exit_code=1
	elif [[ "$rc" != 0 ]]; then
		job_log_at "$dir" "$id" "Exited with status $rc"
	fi
	[[ -z "$session" ]] || job_log_at "$dir" "$id" "Session: $session"
	tmp="$dir/$id.exit.tmp"
	if ! (umask 077 && printf '%s\n' "$exit_code" >"$tmp") 2>/dev/null || ! mv -f "$tmp" "$dir/$id.exit" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		echo "Warning: could not write exit status for external job $id to $dir/$id.exit." >&2
	fi
}

job_log_at() { # <dir> <id> <line>
	printf '%s\n' "$3" >>"$1/$2.log" 2>/dev/null || true
}
