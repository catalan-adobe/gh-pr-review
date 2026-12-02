#!/usr/bin/env bash
# The `gh pr-review shepherd` subcommand: drafts the next move for stuck PRs, one proposal per PR, which waits in the
# inbox until approved, edited or rejected. The model proposes, the code acts: the rules are in lib/shepherd.jq.
# Functions only.

# The marker every text the shepherd posts carries, before its id, and the footer's start.
SHEPHERD_MARKER="<!-- gh-pr-review shepherd id="
SHEPHERD_FOOTER="*Drafted by gh pr-review shepherd"

# Fails (1), with a message, when GH_PR_REVIEW_SHEPHERD=off: every shepherd command is off then.
shepherd_on() {
	[[ "${GH_PR_REVIEW_SHEPHERD:-}" != off ]] && return 0
	echo "The shepherd is off (GH_PR_REVIEW_SHEPHERD=off)." >&2
	return 1
}

# Prints the config's shepherd.<key>, a whole number, else <default>. Fails (1) with a message on another value.
shepherd_config_int() { # <key> <default>
	local v
	v=$(config_get ".shepherd.$1" "$2") || return 1
	[[ "$v" =~ ^[0-9]+$ ]] || {
		echo "Error: the config's shepherd.$1 must be a whole number: $(config_file)" >&2
		return 1
	}
	printf '%s\n' "$((10#$v))"
}

# Prints the time now in UTC, as <format> (date's).
shepherd_now() { # <format>
	date -u "+$1"
}

# Prints every proposal file of the state folder, one per line: <state>/<host>/<owner>/<repo>/<N>/shepherd/*.json.
shepherd_files() {
	local root
	root=$(state_root)
	[[ -d "$root" ]] || return 0
	find "$root" -mindepth 6 -maxdepth 6 -type f -path '*/shepherd/*.json' ! -name '.*' 2>/dev/null | sort
}

# Prints <filter>'s output over each proposal file (jq -c, lib/ on its path, input_filename the file, [<jq-arg>...]
# before the filter), in one jq call; one call per file when one of them is not JSON, which is then left out.
shepherd_scan() { # <filter> [<jq-arg>...]
	local filter=$1 files out file
	shift
	files=$(shepherd_files)
	[[ -n "$files" ]] || return 0
	if out=$(tr '\n' '\0' <<<"$files" | xargs -0 jq -c -L "${LIB_DIR:?}" "$@" "$filter" 2>/dev/null); then
		[[ -z "$out" ]] || printf '%s\n' "$out"
		return 0
	fi
	while IFS= read -r file; do
		jq -c -L "$LIB_DIR" "$@" "$filter" "$file" 2>/dev/null || true
	done <<<"$files"
}

# Prints the file of the proposal <id>. Fails (1), with a message, when there is none.
shepherd_find() { # <id>
	local file
	if [[ ! "$1" =~ ^[A-Za-z0-9._-]+$ ]]; then
		echo "Error: not a proposal id: $1 (gh pr-review shepherd inbox lists them)" >&2
		return 1
	fi
	# shellcheck disable=SC2016 # $id is a jq variable
	file=$(shepherd_scan 'select(type == "object" and .id == $id) | input_filename' -r --arg id "$1" | head -n 1)
	if [[ -z "$file" ]]; then
		echo "Error: no proposal $1 (gh pr-review shepherd inbox lists the pending ones)" >&2
		return 1
	fi
	printf '%s\n' "$file"
}

# Writes <json> to <file>, 0600, atomically (status_write). Fails (1) with a message.
shepherd_save() { # <file> <content>
	status_write "$1" "$2" || {
		echo "Error: could not write $1" >&2
		return 1
	}
}

# Prints <body> as the shepherd posts it: without any line that is a gh-pr-review marker (a marker the model or an edit
# left, or a round's), without the footer an earlier wrap added, then the footer and the marker of <id>.
shepherd_wrap() { # <id> <model> <body>
	local body
	body=$(shepherd_unwrap <<<"$3")
	printf '%s\n\n---\n%s · model: %s · approved by a person before posting*\n%s%s -->\n' \
		"$body" "$SHEPHERD_FOOTER" "$2" "$SHEPHERD_MARKER" "$1"
}

# Prints the text on stdin without the marker lines and the footer shepherd_wrap adds (a `---` line, then the footer
# line), and without leading or trailing blank lines.
shepherd_unwrap() {
	awk -v footer="$SHEPHERD_FOOTER" '
		/^[ \t]*<!-- gh-pr-review[ :].*-->[ \t]*$/ { next }
		index($0, footer) == 1 { if (n > 0 && lines[n] == "---") n--; next }
		{ lines[++n] = $0 }
		END {
			s = 1; while (s <= n && lines[s] ~ /^[ \t]*$/) s++
			e = n; while (e >= s && lines[e] ~ /^[ \t]*$/) e--
			for (i = s; i <= e; i++) print lines[i]
		}'
}

# Prints a new proposal id, <repo>-<N>-<yymmdd>T<HHMMSS>: the repo's name in lowercase, its characters other than
# letters, digits, . and _ as one -, so that it fits a marker (no --) and a shell word. With -2, -3… when it is taken.
shepherd_new_id() { # <repo> <N> <time: yymmddTHHMMSS>
	local base id n=1 taken
	base=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._' '-' | tr -s '-')
	base="${base#-}"
	base="${base%-}-$2-$3"
	taken=$(shepherd_scan '.id // empty | strings' -r)
	id=$base
	while grep -qxF -- "$id" <<<"$taken"; do
		n=$((n + 1))
		id="$base-$n"
	done
	printf '%s\n' "$id"
}

# Prints the PR's folder of the proposal file <file>: the folder above its shepherd/.
shepherd_pr_dir() { # <file>
	local d=${1%/*}
	printf '%s\n' "${d%/shepherd}"
}

# Takes the lock of the PR's proposals, <pr-dir>/shepherd/lock, waiting 10 s at most: proposals are written, edited,
# rejected and applied under it.
shepherd_lock() { # <pr-dir>
	mkdir -p "$1/shepherd" && chmod 700 "$1/shepherd" && lock_take "$1/shepherd/lock" "shepherd command on this PR" 10
}

shepherd_unlock() { # <pr-dir>
	lock_release "$1/shepherd/lock" || true
}

# Stores a new proposal and prints its file. In: <proposal> JSON with pr {key, url, title, host (host_key's), owner,
# repo, number}, account {host, user}, model, change_key, why, proposal ({action, reason, body?, reviewers?, issue?}:
# shepherd_check's) and created_at. Adds schema, id, state pending, md_path; writes <time>-<action>.json and, but for
# none, .md (what is posted: the body, or the issue's body, with the footer and the marker). The PR's older pending
# proposals become stale. Under the PR's proposals lock.
shepherd_store() { # <proposal-json> <time: yyyymmddTHHMMSSZ> <id-time: yymmddTHHMMSS>
	local p=$1 dir id action base json md="" text file old rc=0
	dir=$(pr_state_dir "$(jq -r .pr.host <<<"$p")" "$(jq -r .pr.owner <<<"$p")" "$(jq -r .pr.repo <<<"$p")" \
		"$(jq -r .pr.number <<<"$p")") || return 1
	PR_STATE_DIR=$dir pr_state_mkdir || return 1
	shepherd_lock "$dir" || return 1
	{
		action=$(jq -r .proposal.action <<<"$p")
		id=$(shepherd_new_id "$(jq -r .pr.repo <<<"$p")" "$(jq -r .pr.number <<<"$p")" "$3") &&
			base="$dir/shepherd/$2-$action" && {
			while [[ -e "$base.json" ]]; do base="$base-x"; done
			[[ "$action" == none ]] || md="$base.md"
			json=$(jq --arg id "$id" --arg md "$md" \
				'{schema: 1, id: $id, state: "pending"} + . + {md_path: (if $md == "" then null else $md end)}' <<<"$p")
		} && {
			[[ -z "$md" ]] || {
				text=$(jq -r '.proposal | .body // .issue.body' <<<"$p") &&
					shepherd_save "$md" "$(shepherd_wrap "$id" "$(jq -r .model <<<"$p")" "$text")"
			}
		} && {
			# The older pending ones: stale.
			while IFS= read -r file; do
				[[ "$file" != "$dir/shepherd/"*.json ]] && continue
				old=$(jq -c --arg id "$id" --arg at "$(jq -r .created_at <<<"$p")" \
					'select(.state == "pending") | .state = "stale" | .stale_reason = "replaced by \($id)"
					| .decided_at = $at' "$file" 2>/dev/null) || continue
				[[ -z "$old" ]] || shepherd_save "$file" "$old" || true
			done < <(shepherd_files | grep -F -- "$dir/shepherd/" || true)
			shepherd_save "$base.json" "$json"
		}
	} || rc=1
	shepherd_unlock "$dir"
	[[ $rc == 0 ]] && printf '%s\n' "$base.json"
}

# Sets <file>'s proposal to <jq> applied to it (with $at, the time now), under the PR's proposals lock, when its state
# is still <state>. Fails (1), with a message, when it is not.
shepherd_update() { # <file> <state> <jq> [--arg name value]...
	local file=$1 want=$2 filter=$3 dir state json rc=0
	shift 3
	dir=$(shepherd_pr_dir "$file")
	shepherd_lock "$dir" || return 1
	if ! state=$(jq -r .state "$file" 2>/dev/null); then
		echo "Error: could not read $file" >&2
		rc=1
	elif [[ "$state" != "$want" ]]; then
		echo "Error: the proposal is $state, not $want: $(jq -r .id "$file")" >&2
		rc=1
	elif ! json=$(jq --arg at "$(shepherd_now %Y-%m-%dT%H:%M:%SZ)" "$@" "$filter" "$file") ||
		! shepherd_save "$file" "$json"; then
		rc=1
	fi
	shepherd_unlock "$dir"
	return "$rc"
}

# ── inbox, reject, edit ─────────────────────────────────────────────────────────

# Prints inbox --json: {schema, generated_at, proposals}, the pending proposals, newest first.
shepherd_inbox_json() {
	shepherd_scan 'include "shepherd"; select(type == "object" and .state == "pending")
		| shepherd_inbox_entry(input_filename)' | jq -s --arg at "$(shepherd_now %Y-%m-%dT%H:%M:%SZ)" \
		'{schema: 1, generated_at: $at, proposals: (sort_by(.created_at, .id) | reverse)}'
}

# Prints the number of pending proposals per PR, {<key in lowercase>: n}, for status's shepherd_pending.
shepherd_pending_counts() {
	shepherd_scan 'select(type == "object" and .state == "pending") | .pr.key | strings | ascii_downcase' |
		jq -s 'group_by(.) | map({key: .[0], value: length}) | from_entries'
}

cmd_shepherd_inbox() {
	local as_json=false json
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json) as_json=true ;;
		-h | --help)
			echo "Usage: gh pr-review shepherd inbox [--json]"
			echo "The pending proposals across all PRs, newest first: id, PR, action and reason."
			return 0
			;;
		*)
			echo "Unknown option for shepherd inbox: $1" >&2
			return 1
			;;
		esac
		shift
	done
	json=$(shepherd_inbox_json) || return 1
	if [[ "$as_json" == true ]]; then
		printf '%s\n' "$json"
		return 0
	fi
	jq -r '.proposals | if length == 0 then "No pending proposals." else
		(.[] | "\(.id)  \(.key | sub("^github.com/"; ""))  \(.action)\n    \(.reason | gsub("\\s+"; " "))"),
		"", "gh pr-review shepherd approve <id> | edit <id> | reject <id> [--reason <text>]" end' <<<"$json"
}

cmd_shepherd_reject() {
	local id="" reason="" file
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--reason)
			[[ $# -ge 2 ]] || {
				echo "Error: --reason requires a text" >&2
				return 1
			}
			reason=$2
			shift
			;;
		-*)
			echo "Unknown option for shepherd reject: $1" >&2
			return 1
			;;
		*)
			[[ -z "$id" ]] || {
				echo "Extra argument: $1" >&2
				return 1
			}
			id=$1
			;;
		esac
		shift
	done
	[[ -n "$id" ]] || {
		echo "Usage: gh pr-review shepherd reject <id> [--reason <text>]" >&2
		return 1
	}
	file=$(shepherd_find "$id") || return 1
	# shellcheck disable=SC2016 # $at and $r are jq variables
	shepherd_update "$file" pending '.state = "rejected" | .decided_at = $at
		| .rejected_reason = (if $r == "" then null else $r end)' --arg r "$reason" || return 1
	echo "Rejected $id: the shepherd won't propose $(jq -r .proposal.action "$file") on $(jq -r .pr.key "$file")" \
		"again until it changes."
}

cmd_shepherd_edit() {
	local id=${1:-} file md tmp before after body dir json rc=0
	if [[ -z "$id" || $# -gt 1 ]]; then
		echo "Usage: gh pr-review shepherd edit <id>" >&2
		return 1
	fi
	file=$(shepherd_find "$id") || return 1
	md=$(jq -r '.md_path // ""' "$file")
	if [[ "$(jq -r .state "$file")" != pending ]]; then
		echo "Error: the proposal is $(jq -r .state "$file"), not pending: $id" >&2
		return 1
	fi
	if [[ -z "$md" || ! -f "$md" ]]; then
		echo "Error: proposal $id posts nothing, so there is nothing to edit" >&2
		return 1
	fi
	# The editor works on a copy: the proposal changes only once the edit is checked.
	tmp=$(mktemp "${TMPDIR:-/tmp}/gh-pr-review-shepherd.XXXXXX") && mv "$tmp" "$tmp.md" && tmp="$tmp.md" || return 1
	cp "$md" "$tmp"
	before=$(cat "$tmp")
	# shellcheck disable=SC2086 # $EDITOR may hold options ("code --wait")
	${VISUAL:-${EDITOR:-vi}} "$tmp" || rc=$?
	after=$(cat "$tmp")
	rm -f "$tmp"
	if [[ $rc != 0 ]]; then
		echo "Error: the editor failed ($rc): proposal $id unchanged" >&2
		return 1
	fi
	if [[ "$after" == "$before" ]]; then
		echo "No change: proposal $id unchanged."
		return 0
	fi
	body=$(shepherd_unwrap <<<"$after")
	if [[ -z "${body//[[:space:]]/}" ]]; then
		echo "Error: the text is empty: proposal $id unchanged (reject it instead)" >&2
		return 1
	fi
	if [[ ${#body} -gt 60000 ]]; then
		echo "Error: the text is longer than 60000 characters: proposal $id unchanged" >&2
		return 1
	fi
	# The text, then the proposal's edited_at, under the lock, while it is still pending.
	dir=$(shepherd_pr_dir "$file")
	shepherd_lock "$dir" || return 1
	if [[ "$(jq -r .state "$file")" != pending ]]; then
		echo "Error: the proposal is $(jq -r .state "$file") now, not pending: $id unchanged" >&2
		rc=1
	elif ! shepherd_save "$md" "$(shepherd_wrap "$id" "$(jq -r .model "$file")" "$body")" ||
		! json=$(jq --arg at "$(shepherd_now %Y-%m-%dT%H:%M:%SZ)" '.edited_at = $at' "$file") ||
		! shepherd_save "$file" "$json"; then
		rc=1
	fi
	shepherd_unlock "$dir"
	[[ $rc == 0 ]] || return 1
	echo "Edited $id: $md"
}

# The shepherd subcommand: the usage says its forms.
cmd_shepherd() {
	shepherd_on || return 1
	case "${1:-}" in
	inbox)
		shift
		cmd_shepherd_inbox "$@"
		;;
	reject)
		shift
		cmd_shepherd_reject "$@"
		;;
	edit)
		shift
		cmd_shepherd_edit "$@"
		;;
	*)
		echo "gh pr-review shepherd: not yet available" >&2
		return 1
		;;
	esac
}
