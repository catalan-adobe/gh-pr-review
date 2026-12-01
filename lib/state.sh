#!/usr/bin/env bash
# The state folder: one folder per PR for its runs, its lock, pr.json and the last loop check. Functions only.
# PR_STATE_DIR is the PR's folder (pr_state_dir), set by the caller.

# Prints the state folder: $GH_PR_REVIEW_STATE, else $XDG_STATE_HOME/gh-pr-review, else ~/.local/state/gh-pr-review.
# A relative XDG_STATE_HOME is invalid (XDG Base Directory spec), so ignored: ~/.local/state then.
state_root() {
	local xdg="${XDG_STATE_HOME:-}"
	[[ "$xdg" == /* ]] || xdg="$HOME/.local/state"
	echo "${GH_PR_REVIEW_STATE:-$xdg/gh-pr-review}"
}

# Makes a relative $GH_PR_REVIEW_STATE absolute, against the current folder. Called once at launch, before any path
# is derived from it: a run changes folder (into its checkout), and every path must keep meaning the same folder.
state_root_pin() {
	local p="${GH_PR_REVIEW_STATE:-}"
	[[ -n "$p" && "$p" != /* ]] || return 0
	while [[ "$p" == ./* ]]; do p=${p#./}; done
	[[ "$p" != . ]] || p=
	GH_PR_REVIEW_STATE="$PWD${p:+/$p}"
}

# Prints the PR's folder: <state_root>/<host>/<owner>/<repo>/<N>. The run gives the host as host_key gives it
# (lib/clones.sh), so ghe.local:443 and ghe.local share it. GitHub names are case-insensitive, so host, owner and repo
# are lowercased. A part that is empty, `.`, `..` or holds a `/` is an error: the folder never leaves the state folder.
pr_state_dir() { # <host> <owner> <repo> <N>
	local part
	for part in "$1" "$2" "$3" "$4"; do
		if [[ -z "$part" || "$part" == . || "$part" == .. || "$part" == */* ]]; then
			echo "Error: not a usable PR folder name: '$part'" >&2
			return 1
		fi
	done
	echo "$(state_root)/$(tr '[:upper:]' '[:lower:]' <<<"$1/$2/$3")/$4"
}

# Makes <PR_STATE_DIR>, and the folders above it that are missing, readable by this user only (0700) whatever the
# umask: they hold the checkout, the PR's discussion and the reviewer's instructions. The PR's folder is made 0700 even
# when it was there.
pr_state_mkdir() {
	(umask 077 && mkdir -p "${PR_STATE_DIR:?}") && chmod 700 "$PR_STATE_DIR"
}

# Prints the PID in the lock folder <dir> (lock or lock.takeover). Fails (1), printing nothing, when <dir> has no pid
# file: its run released it, or it has no owner yet (lock_claim takes it when empty, refuses it when it holds other
# files), so the caller claims it again rather than read the folder of a lock made since for this one. A pid file that
# is there but empty is one its run is still writing: waits up to ~2 s for it, then prints nothing.
lock_pid() { # <dir>
	local pid n=0
	while [[ -e "$1/pid" ]]; do
		pid=$(cat "$1/pid" 2>/dev/null || true)
		if [[ -n "$pid" || $n -ge 20 ]]; then
			echo "$pid"
			return 0
		fi
		sleep 0.1
		n=$((n + 1))
	done
	return 1
}

# True when the folder <dir> holds an entry other than <name> (any entry, when <name> is not given), <dir> a symlink to
# a folder followed. find tells, and stops at the first one: never decided from the names as text, which drops the
# newlines a name ends with (a file named a newline alone would look like no file, one named pid and a newline like
# pid). Fails (1) when it holds none, (2) when it can't be listed, with find's error on stderr.
dir_holds() { # <dir> [<name>]
	local d=$1 out
	[[ "$d" == /* ]] || d="./$d"
	if [[ -n "${2:-}" ]]; then
		out=$(find "$d/." -mindepth 1 -maxdepth 1 ! -name "$2" -exec printf x \; -quit) || return 2
	else
		out=$(find "$d/." -mindepth 1 -maxdepth 1 -exec printf x \; -quit) || return 2
	fi
	[[ -n "$out" ]]
}

# Makes the lock folder <dir> and claims it with this process's PID in <dir>/pid, or fails (1) when another process has
# it. The claim is the pid file, made by bash with O_EXCL (noclobber): mkdir alone does not decide, since some mkdir
# implementations report success for a folder another process made at the same moment (uutils coreutils 0.10, the
# default mkdir on Ubuntu 26.04). A reader may see the pid file empty for an instant: lock_pid waits for it.
# A lock folder holds its pid file only, and a run makes the pid file before anything could go in it, so a folder that
# was there without a pid file is claimed only when the pid file just made is all it holds. One that holds other files
# is not a lock (another folder at that path, such as a PR's state folder): the pid file just made is removed, and the
# claim fails (2), with an error that names the folder, which is left as it is.
lock_claim() { # <dir>
	local rc=0
	mkdir "$1" 2>/dev/null || [[ -d "$1" ]] || return 1
	(set -C && echo "$$" >"$1/pid") 2>/dev/null || return 1
	# Its pid file alone (dir_holds): one that can't be listed is not claimed.
	dir_holds "$1" pid 2>/dev/null || rc=$?
	[[ $rc != 1 ]] || return 0
	rm -f "$1/pid"
	lock_why "$1" "" notlock || true
	return 2
}

# Removes the lock folder <dir>, whose pid file is this run's or that of a run that is gone: deletes that pid file,
# then the folder with rmdir, which removes it only when empty. Nothing else in it is ever deleted: a lock folder holds
# its pid file alone, so anything else there is someone's data (a PR's state folder at that path). Without a rename
# first, this is still safe against a run claiming the lock meanwhile: no run can make a pid file while this one is
# there (O_EXCL), and once it is gone, a run that makes its own before the rmdir keeps it (rmdir fails on a folder that
# is not empty: the lock is that run's now), and one that makes it after finds no folder, and claims again.
# A lock that is not there is removed. One whose parent folder is read-only, or whose pid file can't be deleted, is
# left as it is: an error that names it, and a failure (1). One that holds other files: its pid file is deleted, the
# folder and the rest are left, and a failure (2), with no message: the caller says what it means.
lock_remove() { # <dir>
	local rc=0
	[[ -e "$1" || -L "$1" ]] || return 0
	if [[ ! -w "$(dirname "$1")" ]] || ! rm -f "$1/pid" 2>/dev/null; then
		echo "Error: could not remove the lock: $1" >&2
		return 1
	fi
	rmdir "$1" 2>/dev/null && return 0
	[[ -e "$1" ]] || return 0
	# What it holds, told by dir_holds: empty, or not listed, rmdir failed otherwise.
	if ! dir_holds "$1" 2>/dev/null; then
		echo "Error: could not remove the lock: $1" >&2
		return 1
	fi
	# Only a pid file: a run claimed the lock meanwhile.
	dir_holds "$1" pid 2>/dev/null || rc=$?
	[[ $rc != 1 ]] || return 0
	return 2
}

# Refuses a lock folder <dir> whose owner can't be established: says why (<reason>, then <note>) and how to remove it:
# a command to paste, its path shell-quoted as one operand. <what> names the run that holds the lock ("review of this
# PR").
lock_refuse() { # <dir> <what> <reason> [<note>]
	echo "Error: $3: $1" >&2
	printf '%s%s rm -rf -- %q\n' "${4:+$4. }" \
		"It is never removed automatically: if no $2 is running, remove it, then run again:" "$1" >&2
	return 1
}

# What the lock folder <dir> is, as lock_take finds it when its claim fails, read only: the one place its decisions
# are made. Prints one of: free (not there, and the folder it goes in can be changed and searched: mkdir makes it);
# empty (a folder without a pid file, holding nothing, whose pid file can be made: claimed; also one whose pid file
# just went); cannot (it can't be made or claimed: the folder it goes in, or the empty lock folder, can't be changed or
# searched, it is not a folder, or its pid file is a symlink that leads nowhere);
# notlock (a folder without a pid file that holds other files: not a lock); nopid (a pid file without a PID, once
# lock_pid has waited for it); live <pid> (held by a process that is alive); dead <pid> (its run is gone: taken over).
lock_state() { # <dir>
	local pid rc=0
	if [[ ! -e "$1" && ! -L "$1" ]]; then
		if [[ -d "${1%/*}" && -w "${1%/*}" && -x "${1%/*}" ]]; then echo free; else echo cannot; fi
		return 0
	fi
	if [[ ! -d "$1" || ! -r "$1" || ! -x "$1" ]]; then
		echo cannot
		return 0
	fi
	# A pid file that is a symlink leading nowhere can't be read, nor made: no claim ever gets it.
	if [[ -L "$1/pid" && ! -e "$1/pid" ]]; then
		echo cannot
		return 0
	fi
	if [[ ! -e "$1/pid" ]]; then
		# Anything in it (dir_holds), or a folder that can't be listed, which lock_claim refuses as well.
		dir_holds "$1" 2>/dev/null || rc=$?
		if [[ $rc != 1 ]]; then
			echo notlock
		elif [[ -w "$1" ]]; then
			echo empty
		else
			echo cannot
		fi
		return 0
	fi
	# Released meanwhile: claimed again.
	pid=$(lock_pid "$1") || {
		echo empty
		return 0
	}
	if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
		echo nopid
	elif kill -0 "$pid" 2>/dev/null; then
		echo "live $pid"
	else
		echo "dead $pid"
	fi
}

# What lock_take would do with the lock folder <lock> as it is, read only (lock_state of the lock, and of
# <lock>.takeover for a lock whose run is gone). Prints one of: free, empty, or takeover <pid> (a lock whose run is
# gone, that the run takes over), which lock_take takes; else why it would refuse it: cannot, notlock, nopid or live
# <pid>, as lock_state; taking <pid> (another run is taking it over), takeover-dead <pid> (a run stopped while taking it
# over), takeover-nopid or takeover-notlock (<lock>.takeover is so); cannot-remove (the dead run's lock can't be
# removed: the folder it is in, or the lock folder itself, is read-only, so its pid file can't be deleted, which
# lock_remove does first, whatever else the lock holds); dead-notlock <pid> (the dead run's lock holds other files
# than its pid file).
lock_probe() { # <lock>
	local state take rc=0
	state=$(lock_state "$1")
	[[ "$state" == "dead "* ]] || {
		echo "$state"
		return 0
	}
	take=$(lock_state "$1.takeover")
	case "$take" in
	"live "*) echo "taking ${take#live }" ;;
	"dead "*) echo "takeover-dead ${take#dead }" ;;
	nopid | notlock) echo "takeover-$take" ;;
	cannot) echo cannot ;;
	*)
		if [[ ! -w "${1%/*}" || ! -w "$1" ]]; then
			echo cannot-remove
		else
			# Its pid file alone (dir_holds); else lock_remove leaves it.
			dir_holds "$1" pid 2>/dev/null || rc=$?
			if [[ $rc != 1 ]]; then
				echo "dead-notlock ${state#dead }"
			else
				echo "takeover ${state#dead }"
			fi
		fi
		;;
	esac
}

# Prints the error lock_take prints when it refuses the lock folder <lock> for <verdict> (lock_probe's, with its <pid>),
# and fails. <what> names the run that holds it ("review of this PR").
lock_why() { # <lock> <what> <verdict> [<pid>]
	local take="$1.takeover" nolock="not a lock folder (it has no pid file, and holds other files); it was left as it is"
	case "$3" in
	cannot) echo "Error: could not take the lock: $1" >&2 ;;
	notlock) echo "Error: $nolock: $1" >&2 ;;
	nopid)
		lock_refuse "$1" "$2" "the lock has no PID, so whether its run is still going can't be checked" \
			"A run killed while taking it leaves it so"
		;;
	live) echo "Error: another $2 is running (pid ${4:-}). Lock: $1" >&2 ;;
	taking) echo "Error: another run is taking over the lock (pid ${4:-}). Lock: $1" >&2 ;;
	takeover-nopid)
		lock_refuse "$take" "$2" "the takeover lock has no PID, so whether its run is still going can't be checked" \
			"A run killed while taking it leaves it so"
		;;
	takeover-dead)
		lock_refuse "$take" "$2" "a run (pid ${4:-}) was stopped while taking over the lock, and left its takeover lock"
		;;
	takeover-notlock) echo "Error: $nolock: $take" >&2 ;;
	cannot-remove) echo "Error: could not remove the lock: $1" >&2 ;;
	dead-notlock)
		echo "Error: not a lock folder (it holds other files than the pid file of a run that is gone): that pid file" \
			"was removed, and the other files were left as they are: $1" >&2
		;;
	esac
	return 1
}

# Fails, printing the error lock_take would print, when lock_take could not take the lock folder <lock> as it is
# (lock_probe); changes nothing. For a preview (gc --dry-run): races and failures of the file system are not foreseen.
lock_check() { # <lock> <what>
	local verdict
	verdict=$(lock_probe "$1")
	case "$verdict" in
	free | empty | "takeover "*) return 0 ;;
	esac
	lock_why "$1" "$2" "${verdict%% *}" "${verdict#* }"
}

# Takes the lock folder <lock>, whose parent is there, with this process's PID in <lock>/pid. <what> names the run
# that holds it, in the messages ("review of this PR"). The run that makes the pid file holds the lock (lock_claim);
# only a PID says who owns a lock, never its age. Each claim is atomic; when it fails, what the lock is decides
# (lock_state), and the messages are lock_why's. An empty lock folder without a pid file is no one's: claimed. One
# without a pid file that holds other files is not a lock: refused at once, and left as it is (lock_claim). While the
# PID in the lock is alive, another run is refused, or with <wait> waits for it, that many seconds at most. A lock whose
# PID is gone (a killed run) is taken over, unless its folder holds other files than the pid file: then it is not a
# lock (lock_remove); the dead run's pid file is removed, the rest left, and the run refused, with an error that names
# it (the next run is refused as for a folder without a pid file that holds other files). A lock whose pid file stays
# empty ~2 s is refused, with the command that removes it: its run may be alive, so it is never removed automatically.
# One run at a time takes a lock over: the one that claims <lock>.takeover. Under it, the lock is checked again and
# replaced only when it still holds the same dead PID, so a run that saw that PID never removes the lock another run
# just took. Nothing else removes a <lock>.takeover: while its PID is alive, another run waits (~10 s at most, then is
# refused); one whose PID is gone, or whose pid file stays empty ~2 s, was left by a run killed while taking over:
# refused, with the command that removes it. A lock that can't be made or claimed is tried 100 times, then refused.
lock_take() { # <lock> <what> [<wait>]
	local lock="$1" take="$1.takeover" state pid tpid n rc tries=0 waited=0 taking=false
	while :; do
		rc=0
		lock_claim "$lock" || rc=$?
		[[ $rc != 0 ]] || break
		[[ $rc != 2 ]] || return 1
		tries=$((tries + 1))
		if [[ $tries -gt 100 ]]; then
			lock_why "$lock" "$2" cannot
			return 1
		fi
		state=$(lock_state "$lock")
		pid=${state#* }
		case "$state" in
		# Released or made meanwhile, or not claimable now: claim again (lock_claim refuses one that is not a lock).
		free | empty | cannot | notlock) continue ;;
		nopid)
			lock_why "$lock" "$2" nopid
			return 1
			;;
		"live "*)
			# Waiting, 0.2 s at a time: each turn is a fresh try.
			if [[ $waited -lt $((${3:-0} * 5)) ]]; then
				[[ $waited -gt 0 ]] || echo "Waiting for another $2 (pid $pid). Lock: $lock" >&2
				waited=$((waited + 1))
				tries=0
				sleep 0.2
				continue
			fi
			lock_why "$lock" "$2" live "$pid"
			return 1
			;;
		esac
		# Its run is gone (dead): take it over, under lock.takeover.
		rc=0
		lock_claim "$take" || rc=$?
		[[ $rc != 2 ]] || return 1
		if [[ $rc != 0 ]]; then
			# Another run is taking over: wait while its PID lives, until it releases lock.takeover.
			n=0
			while :; do
				state=$(lock_state "$take")
				tpid=${state#* }
				case "$state" in
				"live "*) ;;
				nopid)
					lock_why "$lock" "$2" takeover-nopid
					return 1
					;;
				"dead "*)
					# Gone, and lock.takeover still its: its run never released it.
					[[ "$(cat "$take/pid" 2>/dev/null || true)" == "$tpid" ]] || continue
					lock_why "$lock" "$2" takeover-dead "$tpid"
					return 1
					;;
				*) break ;;
				esac
				n=$((n + 1))
				if [[ $n -gt 100 ]]; then
					lock_why "$lock" "$2" taking "$tpid"
					return 1
				fi
				sleep 0.1
			done
			continue
		fi
		# Still the lock seen gone: the same dead PID.
		if [[ "$(cat "$lock/pid" 2>/dev/null || true)" == "$pid" ]]; then
			echo "Note: taking over the lock of a run that is gone (pid $pid): $lock" >&2
			rc=0
			lock_remove "$lock" || rc=$?
			if [[ $rc != 0 ]]; then
				[[ $rc != 2 ]] || lock_why "$lock" "$2" dead-notlock || true
				lock_release "$take" || true
				return 1
			fi
			rc=0
			lock_claim "$lock" || rc=$?
			if [[ $rc == 0 ]]; then
				taking=true
				break
			fi
			if [[ $rc == 2 ]]; then
				lock_release "$take" || true
				return 1
			fi
		fi
		lock_release "$take" || return 1
	done
	# A takeover ends once the lock is claimed. A takeover lock that can't be removed is reported (lock_remove), and the
	# lock is still this run's: once this run is gone, the next one is refused, with the command that removes it.
	[[ $taking == false ]] || lock_release "$take" || true
}

# True when <path> is confirmed not there: the folder it would be in is there and can be searched (or is not a folder),
# or is itself confirmed not there. False when it is there, or can't be told: a folder on the way can't be searched.
path_absent() { # <path>
	local p="$1" up
	while [[ ! -e "$p" && ! -L "$p" ]]; do
		up=${p%/*}
		[[ "$p" == */* ]] || up=.
		[[ -n "$up" ]] || up=/
		if [[ -d "$up" ]]; then
			[[ -x "$up" ]]
			return
		fi
		[[ ! -e "$up" || -L "$up" ]] || return 0
		[[ "$up" != "$p" ]] || return 1
		p=$up
	done
	return 1
}

# Releases the lock folder <lock> (or <lock>.takeover) when this process holds it: a lock that is not there, or holds
# another PID, is left, and the release succeeds. One whose pid file can't be read (a folder on the way can't be
# searched, the file can't be read) may be this run's: it is left as it is, with an error that names it, and a failure.
# Fails, with an error that names it, when the lock can't be removed (lock_remove). One that holds other files than its
# pid file is not a lock: its pid file is removed, the rest left, with a warning that names it; the release succeeds.
lock_release() { # <lock>
	local pid rc=0
	if ! pid=$(cat "$1/pid" 2>/dev/null); then
		! path_absent "$1/pid" || return 0
		echo "Error: could not read the lock's pid file, so the lock was left as it is: $1" >&2
		return 1
	fi
	[[ "$pid" == "$$" ]] || return 0
	lock_remove "$1" || rc=$?
	[[ $rc == 2 ]] || return "$rc"
	echo "Warning: not a lock folder (it holds other files than this run's pid file): that pid file was removed, and" \
		"the other files were left as they are: $1" >&2
}

# Takes the PR's lock: the folder <PR_STATE_DIR>/lock (lock_take), released on exit. A second review of the PR is
# refused while it is held.
pr_lock() {
	pr_state_mkdir || return 1
	lock_take "${PR_STATE_DIR:?}/lock" "review of this PR" || return 1
	trap pr_unlock EXIT
}

# Releases the PR's lock when this process holds it. It runs on exit: a lock that can't be removed is reported
# (lock_remove), and never changes the run's exit status.
pr_unlock() {
	lock_release "${PR_STATE_DIR:?}/lock" || true
}

# Fails, with an error that names it, when <file> is not exactly one JSON object.
pr_json_check() { # <file>
	jq -se 'length == 1 and (.[0] | type) == "object"' "$1" >/dev/null 2>&1 || {
		echo "Error: invalid PR state file: $1" >&2
		return 1
	}
}

# Prints the value of <key> in <PR_STATE_DIR>/pr.json (a string raw, anything else as compact JSON), or nothing when
# it is not there. A file that is not one JSON object is an error that names it.
pr_json_get() { # <key>
	local file="${PR_STATE_DIR:?}/pr.json"
	[[ -e "$file" ]] || return 0
	pr_json_check "$file" || return 1
	jq -rc --arg k "$1" '.[$k] | select(. != null)' "$file" 2>/dev/null || {
		echo "Error: could not read $1 from the PR state file: $file" >&2
		return 1
	}
}

# Sets <key> to the string <value> in <PR_STATE_DIR>/pr.json, made when missing. A file that is not one JSON object
# is an error that names it, and is left as it is. Written to .pr.json.tmp.<pid> next to it, then renamed: a name that
# is the tool's, never one a file of yours may have. Removed when the write fails.
pr_json_set() { # <key> <value>
	local file="${PR_STATE_DIR:?}/pr.json" tmp="$PR_STATE_DIR/.pr.json.tmp.$$" json='{}'
	pr_state_mkdir || return 1
	if [[ -e "$file" ]]; then
		pr_json_check "$file" || return 1
		json=$(jq -c . "$file") || return 1
	fi
	if ! jq --arg k "$1" --arg v "$2" '.[$k] = $v' <<<"$json" >"$tmp" || ! mv "$tmp" "$file"; then
		rm -f "$tmp"
		return 1
	fi
}

# Makes the run folder <PR_STATE_DIR>/run-<UTC time>, 0700, and prints its path. The time is free among the run- and
# preview- folders (else it gets a suffix: -2, -3…), so the preview name the folder may take is free too.
run_dir_new() {
	local stamp name n=1
	stamp=$(date -u +%Y%m%dT%H%M%S)
	name=$stamp
	while [[ -e "$PR_STATE_DIR/run-$name" || -e "$PR_STATE_DIR/preview-$name" ]]; do
		n=$((n + 1))
		name="$stamp-$n"
	done
	pr_state_mkdir && mkdir -m 700 "$PR_STATE_DIR/run-$name" && echo "$PR_STATE_DIR/run-$name"
}

# Gives a finished run folder (run-<time>) its final name and prints its path: round-<K> after a post, or
# preview-<time> for a --no-post run. When that name is taken, or the rename fails, the folder keeps its name.
run_dir_finish() { # <run-dir> <K | preview>
	local target
	if [[ "$2" == preview ]]; then
		target="${1%/*}/preview-${1##*/run-}"
	else
		target="${1%/*}/round-$2"
	fi
	if [[ -e "$target" ]]; then
		echo "Warning: ${target} already exists; the run folder keeps its name." >&2
	elif mv "$1" "$target"; then
		echo "$target"
		return 0
	else
		echo "Warning: could not rename the run folder to ${target}." >&2
	fi
	echo "$1"
}

# Writes the loop check's diagnosis (loop_text) to <PR_STATE_DIR>/loop-check.md: to a temporary file next to it,
# .loop-check.md.tmp.XXXXXX (a name that is the tool's, never one a file of yours may have), moved in once complete,
# so a failed or interrupted check keeps the last diagnosis, and two checks never mix their output.
# A loop-check.md that is there and not a file (a folder, which mv would move the temporary file into) is not
# replaced. A failure is a warning only.
loop_check_save() { # <decision-json>
	local file="${PR_STATE_DIR:?}/loop-check.md" tmp=""
	if ! pr_state_mkdir || ! tmp=$(mktemp "$PR_STATE_DIR/.loop-check.md.tmp.XXXXXX") || ! loop_text "$1" >"$tmp" ||
		[[ -e "$file" && ! -f "$file" ]] || ! mv "$tmp" "$file"; then
		[[ -z "$tmp" ]] || rm -f "$tmp"
		echo "Warning: could not write $file" >&2
	fi
	return 0
}
