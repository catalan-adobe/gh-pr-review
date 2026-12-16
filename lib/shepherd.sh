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
	printf '%s\n\n---\n%s · %s · approved by a person before posting*\n%s%s -->\n' \
		"$body" "$SHEPHERD_FOOTER" "$(model_attribution "$2")" "$SHEPHERD_MARKER" "$1"
}

# The text a proposal posts first, as its .md keeps it: <body> with the footer and the marker (shepherd_wrap), and for
# issue.follow-ups the PR's follow-up issue's identity (lib/followups.sh, which a review's post writes too): the PR's
# marker first, and each item that starts with its finding ID keyed by it. The same text in gives the same text out,
# so the .md, an edit of it and the preview always agree.
shepherd_text() { # <action> <pr-key> <id> <model> <body>
	local text
	text=$(shepherd_wrap "$3" "$4" "$5") || return 1
	if [[ "$1" == issue.follow-ups ]]; then
		text="$(followups_marker "$2")"$'\n'"$(followups_key_lines <<<"$text")" || return 1
	fi
	printf '%s\n' "$text"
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
					shepherd_save "$md" "$(shepherd_text "$action" "$(jq -r .pr.key <<<"$p")" "$id" "$(jq -r .model <<<"$p")" \
						"$text")"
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

# Prints inbox --json: {schema, generated_at, proposals}, the pending proposals, newest first, each with its preview
# (what approving it posts, exactly: shepherd_preview) and its revision (shepherd_revision); both null when its text
# can't be read.
shepherd_inbox_json() {
	local entries line file preview rev out=""
	entries=$(shepherd_scan 'include "shepherd"; select(type == "object" and .state == "pending")
		| shepherd_inbox_entry(input_filename)') || return 1
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		file=$(jq -r .json_path <<<"$line")
		if preview=$(shepherd_preview "$file" 2>/dev/null) && rev=$(shepherd_revision "$file" "$preview"); then
			line=$(jq -c --argjson p "$preview" --arg r "$rev" '. + {preview: $p, revision: $r}' <<<"$line")
		else
			line=$(jq -c '. + {preview: null, revision: null}' <<<"$line")
		fi
		out+="$line"$'\n'
	done <<<"$entries"
	printf '%s' "$out" | jq -s --arg at "$(shepherd_now %Y-%m-%dT%H:%M:%SZ)" \
		'{schema: 1, generated_at: $at, proposals: (sort_by(.created_at, .id) | reverse)}'
}

# Prints the number of pending proposals per PR, {<key in lowercase>: n}, for status's shepherd_pending.
shepherd_pending_counts() {
	shepherd_scan 'select(type == "object" and .state == "pending") | .pr.key | strings | ascii_downcase' |
		jq -s 'group_by(.) | map({key: .[0], value: length}) | from_entries'
}

cmd_shepherd_inbox() {
	local as_json=false json status n=0 partial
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
	# The Stale PRs the shepherd drafts nothing for (shepherd_housekeeping), counted from the last status result: its
	# cache, no gh call. None without a cache by this code. A partial one (an account not read: status prints the rows
	# it has, and exits 1) is counted, and the line names the accounts not read.
	status=$(cmd_status --cached --json --all 2>/dev/null) || true
	if jq -e '.prs | type == "array"' <<<"$status" >/dev/null 2>&1 &&
		n=$(jq -L "$LIB_DIR" 'include "shepherd"; shepherd_housekeeping(now) | .requested + .mine | length' \
			<<<"$status" 2>/dev/null) && [[ "$n" =~ ^[1-9][0-9]*$ ]]; then
		partial=$(jq -r '[.accounts[]? | select(.ok != true) | .user // .host // "an account"] | unique
			| if . == [] then "" else " (partial: \(join(", ")) not read)" end' <<<"$status" 2>/dev/null) || partial=""
		printf '\nHousekeeping: %s stale PRs%s — gh pr-review shepherd --dry-run lists them\n' "$n" "$partial"
	fi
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
	elif ! shepherd_save "$md" "$(shepherd_text "$(jq -r .proposal.action "$file")" "$(jq -r .pr.key "$file")" "$id" \
		"$(jq -r .model "$file")" "$body")" ||
		! json=$(jq --arg at "$(shepherd_now %Y-%m-%dT%H:%M:%SZ)" '.edited_at = $at' "$file") ||
		! shepherd_save "$file" "$json"; then
		rc=1
	fi
	shepherd_unlock "$dir"
	[[ $rc == 0 ]] || return 1
	echo "Edited $id: $md"
}

# ── which PRs ────────────────────────────────────────────────────────────────

# Uses <login>'s token on <api-host> for the rest of this (sub)shell, as -u does (use_gh_user), and checks that gh
# runs as <login> there: the account that listed the PR reads it, and posts on it. Without a stored token for <login>,
# the token gh has now must be <login>'s (one from the environment). Fails (1), with a message, when it is another
# account's, or none.
shepherd_use_account() { # <api-host> <login>
	local token login
	if token=$(gh auth token --hostname "$1" --user "$2" 2>/dev/null) && [[ -n "$token" ]]; then
		case "$1" in
		github.com) export GH_TOKEN="$token" GITHUB_TOKEN="$token" ;;
		*.ghe.com) export GH_TOKEN="$token" GITHUB_TOKEN="$token" GH_ENTERPRISE_TOKEN="$token" \
			GITHUB_ENTERPRISE_TOKEN="$token" ;;
		*) export GH_ENTERPRISE_TOKEN="$token" GITHUB_ENTERPRISE_TOKEN="$token" ;;
		esac
	fi
	if ! login=$(gh api --hostname "$1" user --jq .login 2>/dev/null) || [[ -z "$login" ]]; then
		echo "Error: could not read the gh account on $1 (check gh auth and network)" >&2
		return 1
	fi
	if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$login")" != "$(tr '[:upper:]' '[:lower:]' <<<"$2")" ]]; then
		echo "Error: gh runs as $login on $1, not as $2, the account that listed the PR: refused" \
			"(gh auth login --hostname $1 as $2)" >&2
		return 1
	fi
}

# Prints the PR as `gh pr view --json` gives it: what shepherd_facts reads, and the discussion for the prompt.
shepherd_pr_view() { # <api-host> <owner> <repo> <N>
	local fields=state,headRefOid,author,title,body,url,reviews,reviewRequests,comments,updatedAt
	gh pr view "$4" --repo "$1/$2/$3" --json "$fields,additions,deletions,changedFiles" 2>/dev/null || {
		echo "Error: could not read $2/$3#$4 (check gh auth and network)" >&2
		return 1
	}
}

# Prints shepherd_facts (lib/shepherd.jq) of <view> (shepherd_pr_view's), for the account <me>: each review marked
# generated or not by the rule every reader of the history uses (is_generated_review).
shepherd_facts_json() { # <view-json> <me>
	# shellcheck disable=SC2016 # $me is a jq variable
	jq -c -L "${LIB_DIR:?}" --arg me "$2" 'include "records"; include "shepherd";
		.reviews |= map(. + {generated: (.body | is_generated_review)}) | shepherd_facts($me)' <<<"$1"
}

# Prints the PR's change key now (shepherd_key in lib/shepherd.jq) from <facts> (shepherd_facts_json's) and <view>
# (shepherd_pr_view's), the same way when it is drafted and when it is approved. rounds: the number of its trusted
# rounds, read from its reviews as rounds and status read them (round_records: a generated header, not pending, a
# trusted author or <me>). label: its status label by status's rules (status_label in lib/status.jq: Stale after
# STATUS_STALE_DAYS without an update, else its loop label, In review or New), from those rounds, their loop check, its
# reviews, its author and its update time. The PR: resolve_target's.
# shellcheck disable=SC2153 # OWNER etc.: resolve_target's
shepherd_key_now() { # <facts-json> <view-json> <me>
	local reviews records loop
	reviews=$(fetch_reviews "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") &&
		records=$(round_records "$GH_HOST_NAME" "$OWNER" "$REPO" "$PR_NUM" "$3" <<<"$reviews") &&
		loop=$(loop_decide_json "$records" "$(jq -c '{lines: ((.additions // 0) + (.deletions // 0)), files: .changedFiles}' \
			<<<"$2")" "$(jq -r '.headRefOid // ""' <<<"$2")" false) || return 1
	# Records, reviews and the view on stdin: a long history is never one argument.
	# shellcheck disable=SC2016 # $loop etc. are jq variables
	printf '%s\n%s\n%s\n' "$records" "$reviews" "$2" | jq -c -n -L "${LIB_DIR:?}" --argjson loop "$loop" --argjson f "$1" \
		--argjson stale "$((STATUS_STALE_DAYS * 86400))" 'include "status"; include "shepherd";
		input as $records | input as $reviews | input as $v
		| status_label($records; $loop; [$reviews[] | select(.state != "PENDING")];
			{login: ($v.author.login // "ghost"), type: (if $v.author.is_bot == true then "Bot" else "User" end)};
			now - ($v.updatedAt | fromdateiso8601); $stale) as $label
		| $f | shepherd_key($records | length; $label)'
}

# Prints the latest proposal of the PR whose folder is <pr-dir> (by creation), or nothing.
shepherd_last() { # <pr-dir>
	local f
	for f in "$1"/shepherd/*.json; do
		[[ ! -f "$f" ]] || jq -c 'select(type == "object" and .id != null)' "$f" 2>/dev/null || true
	done | jq -cs 'sort_by(.created_at, .id) | last // empty'
}

# Prints the PR's folder for a status entry (<key>: host/owner/repo#N).
shepherd_key_dir() { # <key>
	local k=$1 n
	n=${k##*#}
	k=${k%#*}
	pr_state_dir "${k%%/*}" "$(cut -d/ -f2 <<<"$k")" "$(cut -d/ -f3 <<<"$k")" "$n"
}

# 0 when a review of the PR whose folder is <pr-dir> is running: its lock, <pr-dir>/lock, is held by a live process (or
# being taken over, or its pid file not written yet).
shepherd_busy() { # <pr-dir>
	[[ -e "$1/lock" || -L "$1/lock" ]] || return 1
	case "$(lock_probe "$1/lock")" in
	"live "* | "taking "* | nopid) return 0 ;;
	esac
	return 1
}

# Looks at one candidate (shepherd_candidates' {pr, why, nudge_mine}), in a subshell of its own (the account's token stays in it):
# skips it when a review of it is running (11, printed), before any call; reads the PR with the account that listed
# it, and its change key. 12 when that read takes it off the list (shepherd_moved: printed). 10 when the key is its last
# proposal's (nothing changed since: printed). With <dry-run> true,
# prints what it would look at, and why. Else drafts the proposal (shepherd_propose). Fails (1) with a message.
shepherd_pr() { # <candidate-json> <dry-run> <model>
	local c=$1 url key api owner repo n account view facts ckey dir last moved
	url=$(jq -r .pr.url <<<"$c")
	key=$(jq -r .pr.key <<<"$c")
	account=$(jq -r .pr.account <<<"$c")
	if [[ ! "$url" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
		echo "Error: not a PR URL: $url" >&2
		return 1
	fi
	api=$(gh_api_host "${BASH_REMATCH[1]}")
	owner=${BASH_REMATCH[2]} repo=${BASH_REMATCH[3]} n=${BASH_REMATCH[4]}
	dir=$(shepherd_key_dir "$key") || return 1
	# Before anything else: a review of the PR running (its lock held), whether or not the PR has a review worktree
	# here. Its round will move the PR: the next run looks at it.
	if shepherd_busy "$dir"; then
		printf '  skip %s: a review of it is running (the next run looks at it)\n' "$key"
		return 11
	fi
	shepherd_use_account "$api" "$account" || return 1
	resolve_target "$url"
	view=$(shepherd_pr_view "$api" "$owner" "$repo" "$n") || return 1
	if ! facts=$(shepherd_facts_json "$view" "$account") ||
		! ckey=$(shepherd_key_now "$facts" "$view" "$account"); then
		echo "Error: could not read $key" >&2
		return 1
	fi
	# What the fresh read says can take it off the list (shepherd_moved): Stale now, or my PR's nudge with activity
	# since the status was read. Skipped (12, printed) before a dry run's line or any model call.
	# shellcheck disable=SC2016 # $l etc. are jq variables
	moved=$(jq -r -L "$LIB_DIR" --arg l "$(jq -r .label <<<"$ckey")" --arg u "$(jq -r '.updatedAt // ""' <<<"$view")" \
		--argjson d "$STATUS_STALE_DAYS" 'include "shepherd"; shepherd_moved($l; $u; $d) // empty' <<<"$c") || return 1
	if [[ -n "$moved" ]]; then
		printf '  skip %s: %s\n' "$key" "$moved"
		return 12
	fi
	last=$(shepherd_last "$dir")
	# shellcheck disable=SC2016 # $k is a jq variable
	if [[ -n "$last" ]] && jq -e -L "$LIB_DIR" --argjson k "$ckey" 'include "shepherd"; shepherd_same_key(.change_key; $k)' \
		<<<"$last" >/dev/null 2>&1; then
		printf '  skip %s: unchanged since its last proposal, %s (%s)\n' "$key" "$(jq -r .id <<<"$last")" \
			"$(jq -r .state <<<"$last")"
		return 10
	fi
	if [[ "$2" == true ]]; then
		printf '  %s  %s  (turn: %s)\n' "$key" "$(jq -r '.why | join(" · ")' <<<"$c")" "$(jq -r .pr.turn.who <<<"$c")"
		return 0
	fi
	shepherd_propose "$c" "$view" "$facts" "$ckey" "$dir" "$3"
}

# ── the pi call ──────────────────────────────────────────────────────────────

# The most bytes of the prompt: 200 KB. pi reads it on its stdin, so no argument limit applies; this keeps it well
# within a model's context. The fixed part (the instructions, the catalog, the status entry, the rejected proposals)
# comes whole. The long inputs (the loop diagnosis, the round records, the latest review, the discussion) share what
# is left, in that order: each gets at most an equal part of what the ones before it left, and is cut there with a
# note. The whole files stay in the run's context folder.
SHEPHERD_PROMPT_CAP=200000

# Prints the rejected proposals of the PR whose folder is <pr-dir> under the change key <key>, [{action, reason}]: the
# actions not to propose again until the PR changes.
shepherd_rejected() { # <pr-dir> <key-json>
	local f
	for f in "$1"/shepherd/*.json; do
		[[ ! -f "$f" ]] || jq -c 'select(type == "object" and .state == "rejected")' "$f" 2>/dev/null || true
	done | jq -cs -L "${LIB_DIR:?}" --argjson k "$2" 'include "shepherd";
		map(select(shepherd_same_key(.change_key; $k)) | {action: .proposal.action, reason: .rejected_reason})'
}

# The most characters of one comment, review or thread the discussion quotes: a long one is cut there, with a note, so
# that one long text does not take the discussion's whole part of the prompt (SHEPHERD_PROMPT_CAP).
SHEPHERD_EXCERPT=10000

# Prints the PR's discussion as Markdown: the description, the comments and reviews (a gh-pr-review round only named:
# the round records and the latest review have it), then the review threads, each text cut at SHEPHERD_EXCERPT
# characters. In: <view> (shepherd_pr_view's) and <threads> (fetch_pr_threads'), which go to jq on its stdin: a long
# history is never one argument.
shepherd_discussion() { # <view-json> <threads-json>
	printf '%s\n%s\n' "$1" "$2" | jq -r -n -L "${LIB_DIR:?}" --argjson cap "$SHEPHERD_EXCERPT" 'include "records";
		def cut: if length > $cap then .[:$cap] + "\n\n(cut here, after \($cap) of its \(length) characters)" else . end;
		input as $v | input as $t
		| "# Description\n\n\(($v.body // "") | if . == "" then "(none)" else . end)\n",
		"# Conversation\n",
		([($v.comments[]? | {who: .author.login, kind: "comment", at: .createdAt, body}),
			($v.reviews[]? | {who: .author.login, kind: .state, at: .submittedAt,
				body: (if .body | is_generated_review then "(a gh-pr-review round: see the round records)" else .body end)})]
		| map(select((.body // "") != "")) | sort_by(.at)
		| if length == 0 then "(no comments or reviews)\n" else .[] | "## \(.who) · \(.kind) · \(.at)\n\n\(.body | cut)\n" end),
		"# Review threads\n",
		($t.threads | if length == 0 then "(none)" else .[]
			| "## \(.path)\(if .line then ":\(.line)" else "" end) · \(.state) · \(.author // "ghost") (\(.comments) comments)\n\n\(.body // "" | cut)\n" end)'
}

# Prints <file>, cut at <bytes> with a note when it is longer.
shepherd_quote() { # <file> <bytes>
	local size
	size=$(($(wc -c <"$1")))
	if [[ $size -le $2 ]]; then
		cat "$1"
		return 0
	fi
	head -c "$2" "$1"
	printf '\n\n(cut here, after %s of its %s bytes: the prompt is at most %s bytes)\n' "$2" "$size" "$SHEPHERD_PROMPT_CAP"
}

# Prints the bytes each of <file>... may take in the prompt, one per line (SHEPHERD_PROMPT_CAP): an equal part of
# <budget> for the first, then of what it left for the next, and so on.
shepherd_shares() { # <budget> <file>...
	local left=$1 n size share f
	shift
	n=$#
	for f in "$@"; do
		share=0
		[[ $left -le 0 ]] || share=$((left / n))
		size=$(($(wc -c <"$f")))
		[[ $size -le $share ]] || size=$share
		printf '%s\n' "$share"
		left=$((left - size))
		n=$((n - 1))
	done
}

# Writes the prompt to <run>/prompt.md from the context files in <run>/context, at most SHEPHERD_PROMPT_CAP bytes.
# <account>: who runs the shepherd.
shepherd_prompt() { # <run> <account> <key>
	local ctx=$1/context shares
	{
		cat <<EOF
You are the shepherd of a GitHub pull request's review loop: $3. You read what happened on the PR and draft the
one next move that helps it most. You only propose: the tool shows your proposal to $2, who runs gh pr-review and
approves, edits or rejects it before anything is posted.

You have no tools: no shell, no files, no GitHub access. Everything you know about the PR is in this prompt: answer
from it.

## Your reply

Exactly one JSON object, in a \`\`\`json fenced block, and nothing after it:

\`\`\`json
{"action": "<one of the catalog>", "reason": "<one or two sentences for $2: why this, now; not posted>",
 "body": "<Markdown posted on the PR, when the action needs one>",
 "reviewers": ["<logins to re-request, comment.nudge only, from the involved list>"],
 "issue": {"title": "<issue title>", "body": "<Markdown checklist>"}}
\`\`\`

- Only the fields the action needs. "none" needs only a reason: choose it when nothing clearly helps.
- Texts are GitHub Markdown, posted as written, as $2. Be short, concrete and polite. Quote numbers and findings from
  the round records; never invent them. No HTML comments: the tool adds its own footer and marker.

## Action catalog

EOF
		jq -r 'to_entries[] | "### \(.key)\n\n\(.value.purpose)\n\nNeeds: \(.value.needs + .value.optional
			| if . == [] then "a reason only" else join(", ") end)\n\n" + (.value.constraints | map("- " + .) | join("\n")) + "\n"' \
			"$ctx/catalog.json"
		# shellcheck disable=SC2016 # Markdown's backticks
		printf '## The PR now (the status entry)\n\nWhy the shepherd looks at it: %s\n\n```json\n%s\n```\n\n' \
			"$(jq -r '.why | join(", ")' "$ctx/status.json")" "$(jq '.pr' "$ctx/status.json")"
		printf 'Involved (a nudge may re-request them): %s\n\n' \
			"$(jq -r '.involved | if . == [] then "nobody" else join(", ") end' "$ctx/facts.json")"
		printf '## Proposals rejected in this state of the PR (do not propose these actions again)\n\n%s\n\n' \
			"$(jq -r 'if . == [] then "(none)" else .[] | "- \(.action): \(.reason // "no reason given")" end' "$ctx/rejected.json")"
	} >"$1/prompt.md" || return 1
	# What the fixed part left, less 2000 bytes for the headings and the cut notes below.
	shares=$(shepherd_shares $((SHEPHERD_PROMPT_CAP - $(wc -c <"$1/prompt.md") - 2000)) "$ctx/loop-check.md" \
		"$ctx/rounds.json" "$ctx/latest-review.md" "$ctx/pr-discussion.md") || return 1
	{
		printf '## Loop diagnosis\n\n'
		shepherd_quote "$ctx/loop-check.md" "$(sed -n 1p <<<"$shares")"
		printf '\n## Round records, oldest first\n\n```json\n'
		shepherd_quote "$ctx/rounds.json" "$(sed -n 2p <<<"$shares")"
		printf '\n```\n\n## Latest review\n\n'
		shepherd_quote "$ctx/latest-review.md" "$(sed -n 3p <<<"$shares")"
		printf '\n## Discussion\n\n'
		shepherd_quote "$ctx/pr-discussion.md" "$(sed -n 4p <<<"$shares")"
	} >>"$1/prompt.md"
}

# Prints the last ```json fenced block of the reply in <file>, else the whole reply when it is one JSON object.
shepherd_reply_json() { # <file>
	local block
	block=$(awk '/^[ \t]*```json[ \t]*$/ { on = 1; cur = ""; next }
		on && /^[ \t]*```[ \t]*$/ { on = 0; last = cur; found = 1; next }
		on { cur = cur $0 "\n" }
		END { if (found) printf "%s", last }' "$1")
	[[ -n "$block" ]] || block=$(cat "$1")
	jq -ce 'select(type == "object")' <<<"$block" 2>/dev/null
}

# Removes shepherd_propose's private folder.
shepherd_release() {
	[[ -z "${SHEPHERD_TMP:-}" ]] || rm -rf "$SHEPHERD_TMP"
	SHEPHERD_TMP=""
}

# Runs <command> (the drafting pi) in pi_env's sandbox, without the GitHub tokens of the environment, and with gh's
# config in <gh-config-dir>, an empty private folder: no gh login of this machine reaches it either.
shepherd_pi_env() { # <bin-dir> <gh-config-dir> <command> [args...]
	local bin=$1 ghc=$2
	shift 2
	pi_env "$bin" env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
		GH_CONFIG_DIR="$ghc" "$@"
}

# Fails, saying why, for the PR <key>: no proposal. Keeps the reason in <run>/error.txt when given.
shepherd_fail() { # <key> <message> [<run>]
	echo "  $1: no proposal: $2" >&2
	[[ -z "${3:-}" ]] || printf '%s\n' "$2" >>"$3/error.txt" 2>/dev/null || true
	return 1
}

# Drafts the proposal for one PR: gathers its context, runs pi once on the prompt, checks the reply against the
# catalog, and stores the proposal (shepherd_store). Runs in shepherd_pr's subshell. The model only drafts: pi runs
# with no tools at all (pi_args --no-tools: no shell, no file, no extension or MCP tool), in a private temporary
# folder, without the GitHub tokens and with an empty gh config folder (shepherd_pi_env). Everything it reads is in its
# prompt; only the executor writes, after approval. Prints the proposal, or fails saying why.
# OWNER, REPO, PR_NUM, GH_API_HOST and GH_HOST_NAME: resolve_target's.
# shellcheck disable=SC2153
shepherd_propose() { # <candidate-json> <view-json> <facts-json> <key-json> <pr-dir> <model>
	local c=$1 view=$2 facts=$3 ckey=$4 dir=$5 model=$6 key t run ctx records threads bodies decision
	local code=0 reply check proposal file action at
	key=$(jq -r .pr.key <<<"$c")
	resolve_target "$(jq -r .pr.url <<<"$c")"
	t=$(shepherd_now %Y%m%dT%H%M%SZ)
	# shellcheck disable=SC2034 # read by pr_state_mkdir and pr_json_get
	PR_STATE_DIR=$dir
	pr_state_mkdir || return 1
	run="$dir/shepherd/run-$t"
	ctx="$run/context"
	if ! (umask 077 && mkdir -p "$ctx"); then
		shepherd_fail "$key" "could not make $run"
		return 1
	fi
	# The context: every round record and the loop decision (rounds_model), the description and threads, the reviews.
	if ! records=$(rounds_model true) || ! threads=$(fetch_pr_threads "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") ||
		! bodies=$(round_review_bodies <<<"$records"); then
		shepherd_fail "$key" "could not read its rounds and discussion" "$run"
		return 1
	fi
	decision=$(jq -c .decision <<<"$records")
	if ! jq '.records' <<<"$records" >"$ctx/rounds.json" || ! jq '{pr, why}' <<<"$c" >"$ctx/status.json" ||
		! printf '%s\n' "$facts" >"$ctx/facts.json" ||
		! jq -r 'last // "(no gh-pr-review round yet)"' <<<"$bodies" >"$ctx/latest-review.md" ||
		! shepherd_discussion "$view" "$threads" >"$ctx/pr-discussion.md" ||
		! { loop_text "$decision" && { [[ ! -f "$dir/loop-check.md" ]] ||
			printf '\nThe last run the loop check stopped said:\n\n%s\n' "$(cat "$dir/loop-check.md")"; }; } \
			>"$ctx/loop-check.md" ||
		! jq -n -L "$LIB_DIR" 'include "shepherd"; shepherd_catalog' >"$ctx/catalog.json" ||
		! shepherd_rejected "$dir" "$ckey" >"$ctx/rejected.json" ||
		! shepherd_prompt "$run" "$(jq -r .pr.account <<<"$c")" "$key"; then
		shepherd_fail "$key" "could not write its context in $ctx" "$run"
		return 1
	fi
	# pi: no tools, in a private folder (its work folder and an empty gh config folder), removed after.
	trap shepherd_release EXIT
	if ! SHEPHERD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/gh-pr-review-shepherd.XXXXXX") ||
		! (umask 077 && mkdir "$SHEPHERD_TMP/work" "$SHEPHERD_TMP/gh"); then
		shepherd_release
		shepherd_fail "$key" "could not make a private folder for the model call" "$run"
		return 1
	fi
	pi_bin "$run/bin"
	pi_args "$model" "pr-shepherd #${PR_NUM} ${OWNER}/${REPO}" --no-tools
	echo "  $key: asking ${model}…"
	# The prompt on its stdin, from its file: never the stdin of the loop over the PRs (the next PRs' lines).
	(cd "$SHEPHERD_TMP/work" && shepherd_pi_env "$run/bin" "$SHEPHERD_TMP/gh" pi ${PI_ARGS[@]+"${PI_ARGS[@]}"}) \
		<"$run/prompt.md" >"$run/reply.md" 2>"$run/pi.err" || code=$?
	shepherd_release
	trap - EXIT
	if [[ $code != 0 ]]; then
		shepherd_fail "$key" "pi failed ($code): $run/pi.err" "$run"
		return 1
	fi
	# The reply, checked against the catalog.
	if ! reply=$(shepherd_reply_json "$run/reply.md"); then
		shepherd_fail "$key" "the reply is not one JSON object: $run/reply.md" "$run"
		return 1
	fi
	# shellcheck disable=SC2016 # $inv is a jq variable
	check=$(jq -c -L "$LIB_DIR" --argjson inv "$(jq -c .involved <<<"$facts")" 'include "shepherd"; shepherd_check($inv)' \
		<<<"$reply") || check='{"ok": false, "error": "the reply could not be checked"}'
	if [[ "$(jq -r .ok <<<"$check")" != true ]]; then
		shepherd_fail "$key" "$(jq -r .error <<<"$check") ($run/reply.md)" "$run"
		return 1
	fi
	proposal=$(jq -c .proposal <<<"$check")
	action=$(jq -r .action <<<"$proposal")
	if jq -e --arg a "$action" 'any(.[]; .action == $a)' "$ctx/rejected.json" >/dev/null; then
		shepherd_fail "$key" "$action was rejected for the PR as it is now" "$run"
		return 1
	fi
	at="${t:0:4}-${t:4:2}-${t:6:2}T${t:9:2}:${t:11:2}:${t:13:2}Z"
	# shellcheck disable=SC2016 # $c etc. are jq variables
	if ! proposal=$(jq -nc --argjson c "$c" --argjson p "$proposal" --argjson k "$ckey" --arg api "$GH_API_HOST" \
		--arg model "$model" --arg at "$at" --arg run "$run" --arg owner "$OWNER" --arg repo "$REPO" \
		--argjson n "$PR_NUM" '
		{pr: {key: $c.pr.key, url: $c.pr.url, title: $c.pr.title, host: ($c.pr.key | split("/")[0]), owner: $owner,
			repo: $repo, number: $n},
		account: {host: $api, user: $c.pr.account}, model: $model, change_key: $k, why: $c.why, created_at: $at,
		run_dir: $run, proposal: $p}') || ! file=$(shepherd_store "$proposal" "$t" "${t:2:6}T${t:9:6}"); then
		shepherd_fail "$key" "could not store the proposal" "$run"
		return 1
	fi
	printf '  %s: %s (%s): %s\n' "$key" "$action" "$(jq -r .id "$file")" "$(jq -r .proposal.reason "$file")"
	# The policy decides whether it waits for approval; applying runs approve's executor.
	if [[ "$(shepherd_policy "$file")" == apply ]] && ! (shepherd_execute "$file" >/dev/null); then
		echo "  $key: could not apply $(jq -r .id "$file"); it stays pending" >&2
		return 1
	fi
}

cmd_shepherd_run() {
	# MODEL: the launcher's (--model, else GH_PR_REVIEW_MODEL, else the default), as a review's.
	# shellcheck disable=SC2153
	local only="" dry=false user="${GH_PR_REVIEW_USER:-}" model=$MODEL max nudge status rc=0 cands c
	local looked=0 skipped=0 running=0 moved=0 failed=0 left=0 code busy="" hk=""
	local usage="Usage: gh pr-review shepherd [--pr <PR-URL>] [--dry-run] [-u <login>] [--model <id>]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--pr)
			[[ $# -ge 2 && "$2" =~ ^https?://[^/]+/[^/]+/[^/]+/pull/[0-9]+$ ]] || {
				echo "Error: --pr requires a PR URL" >&2
				return 1
			}
			only=$2
			shift
			;;
		--dry-run) dry=true ;;
		-u | --user)
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --user requires a gh login" >&2
				return 1
			}
			user=$2
			shift
			;;
		-m | --model)
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --model requires a model id" >&2
				return 1
			}
			model=$2
			shift
			;;
		-h | --help)
			echo "$usage"
			echo "       gh pr-review shepherd inbox [--json]"
			echo "       gh pr-review shepherd approve <id> [--revision <revision>] [-y] | edit <id> | reject <id> [--reason <text>]"
			echo "approve --revision posts only the draft whose revision (inbox --json) it is; else it exits 7, nothing posted."
			echo "Drafts the next move for the PRs that need one (Churning, Nit loop, a loop check that stops, Ready and"
			echo "waiting, yours waiting on others for shepherd.nudge_after_days, default 7): one model call per PR,"
			echo "one proposal each, which waits in the inbox for you to approve, edit or reject."
			echo "Nothing is posted before you approve it. At most shepherd.max_prs_per_run PRs (default 5), your turn"
			echo "first; a PR unchanged since its last proposal is skipped. --dry-run lists the PRs it would look at,"
			echo "and why, with no model call."
			echo "Stale PRs are never drafted for: the run ends with them, under Housekeeping. -u: one account's PRs."
			echo "GH_PR_REVIEW_SHEPHERD=off turns every shepherd command off."
			return 0
			;;
		*)
			echo "Unknown option for shepherd: $1" >&2
			echo "$usage" >&2
			return 1
			;;
		esac
		shift
	done
	max=$(shepherd_config_int max_prs_per_run 5) || return 1
	shepherd_config_int min_days_between_comments 3 >/dev/null || return 1
	nudge=$(shepherd_config_int nudge_after_days "$(jq -n -L "$LIB_DIR" 'include "shepherd"; shepherd_nudge_after_days')") ||
		return 1
	# The status of every account (or -u's), hidden PRs included: the Stale ones are listed under Housekeeping.
	# Read only: the shepherd never writes the status cache (STATUS_SAVE=false), so a dry run writes nothing, and one
	# account's result (-u) never replaces the cache of all of them.
	status=$(STATUS_SAVE=false cmd_status --json --all ${user:+-u "$user"}) || rc=$?
	if ! jq -e '.prs | type == "array"' <<<"$status" >/dev/null 2>&1; then
		echo "Error: could not read the status of your PRs (gh pr-review status says why)" >&2
		return 1
	fi
	[[ $rc == 0 ]] || echo "Warning: some accounts could not be read; the shepherd looks at the others' PRs" >&2
	# The Stale PRs, which it drafts nothing for: the run ends with them (not with --pr, one PR).
	# shellcheck disable=SC2016 # $d is a jq variable
	[[ -n "$only" ]] || hk=$(jq -r -L "$LIB_DIR" --argjson d "$STATUS_STALE_DAYS" \
		'include "shepherd"; shepherd_housekeeping(now) | shepherd_housekeeping_text($d)' <<<"$status") || return 1
	# shellcheck disable=SC2016 # $only is a jq variable
	cands=$(jq -c -L "${LIB_DIR:?}" --arg only "$only" --argjson n "$nudge" \
		'include "shepherd"; shepherd_candidates(now; $only; {nudge_after_days: $n})[]' <<<"$status") || return 1
	if [[ -z "$cands" ]]; then
		if [[ -n "$only" ]]; then
			echo "Nothing for the shepherd on $only: it is not Churning, a Nit loop, stopped by the loop check, Ready" \
				"and waiting, or yours and waiting on others for $nudge days (and not Stale, or not among your PRs)."
		else
			echo "Nothing for the shepherd: no PR is Churning, a Nit loop, stopped by the loop check, Ready and" \
				"waiting, or yours and waiting on others for $nudge days."
		fi
		[[ -z "$hk" ]] || printf '%s\n' "$hk"
		return 0
	fi
	if [[ "$dry" == true ]]; then
		echo "Dry run: no model call, nothing written. The PRs it would look at (at most $max):"
	elif ! command -v pi >/dev/null; then
		echo "Error: pi (pi-coding-agent) not found: npm install -g @earendil-works/pi-coding-agent" >&2
		return 1
	fi
	while IFS= read -r c; do
		if [[ $looked -ge $max ]]; then
			left=$((left + 1))
			continue
		fi
		code=0
		(shepherd_pr "$c" "$dry" "$model") || code=$?
		case "$code" in
		0) looked=$((looked + 1)) ;;
		10) skipped=$((skipped + 1)) ;;
		11) running=$((running + 1)) ;;
		12) moved=$((moved + 1)) ;;
		*)
			looked=$((looked + 1))
			failed=$((failed + 1))
			;;
		esac
	done <<<"$cands"
	[[ $left == 0 ]] || echo "  … and $left more, after shepherd.max_prs_per_run ($max): the next run looks at them"
	[[ $running == 0 ]] || busy=", $running with a review running"
	[[ $moved == 0 ]] || busy="$busy, $moved skipped: changed since the scan"
	if [[ "$dry" == true ]]; then
		echo "$looked to look at, $skipped unchanged since their last proposal$busy."
	else
		echo "$looked looked at ($failed failed), $skipped unchanged since their last proposal$busy." \
			"gh pr-review shepherd inbox lists the proposals."
	fi
	[[ -z "$hk" ]] || printf '%s\n' "$hk"
	[[ $failed == 0 ]]
}

# ── the executor ─────────────────────────────────────────────────────────────

# The policy: whether a new proposal waits for approval (draft) or is applied at once (apply), which runs the executor
# approve runs (shepherd_execute). v1 drafts every action but none, which posts nothing. A later auto mode decides
# here, from the action, the PR and the config.
shepherd_policy() { # <proposal-file>
	case "$(jq -r .proposal.action "$1")" in
	none) echo apply ;;
	*) echo draft ;;
	esac
}

# Appends one line to <state>/shepherd-log.jsonl (0600) for the applied proposal in <file>.
shepherd_log() { # <file>
	local log line
	log="$(state_root)/shepherd-log.jsonl"
	line=$(jq -c '{at: .applied_at, id, key: .pr.key, url: .pr.url, action: .proposal.action, account, result}' "$1") &&
		(umask 077 && printf '%s\n' "$line" >>"$log") || echo "Warning: could not write $log" >&2
}

# What the comment that links a follow-up issue says in a preview instead of the issue's URL: the issue is opened
# first, when the proposal is approved.
SHEPHERD_ISSUE_URL="<issue URL>"

# Prints what approving the proposal in <file> does, step by step, as JSON: the preview inbox --json shows, and what
# the executor posts (shepherd_execute renders it once, under the PR's lock, and posts its texts). A step:
# {kind: "issue", target: <host/owner/repo>, title, body}, {kind: "comment", target: <PR key>, body}, or
# {kind: "review-request", target: <PR key>, reviewers}. Each body exactly as posted: the .md (or the comment that
# links the issue, SHEPHERD_ISSUE_URL for its URL) with the footer and the marker (shepherd_wrap), so a text changed by
# hand still carries them. none: []. Fails (1), with a message, when the text can't be read, or for an action the
# shepherd does not apply.
shepherd_preview() { # <file>
	local action="" id="" model="" md="" text="" link=""
	eval "$(jq -r '@sh "action=\(.proposal.action // "") id=\(.id // "") model=\(.model // "") md=\(.md_path // "")"' \
		"$1")" || return 1
	case "$action" in
	none)
		echo '[]'
		return 0
		;;
	comment.loop-check | comment.nudge | issue.follow-ups) ;;
	*)
		echo "Error: $action is not an action the shepherd applies" >&2
		return 1
		;;
	esac
	if [[ -z "$md" || ! -f "$md" ]] || ! text=$(cat "$md"); then
		echo "Error: could not read the text of $id: ${md:-no file}" >&2
		return 1
	fi
	text=$(shepherd_text "$action" "$(jq -r .pr.key "$1")" "$id" "$model" "$text") || return 1
	[[ "$action" != issue.follow-ups ]] ||
		link=$(shepherd_wrap "$id" "$model" "The findings that can wait are follow-ups: $SHEPHERD_ISSUE_URL") || return 1
	jq -c --arg text "$text" --arg link "$link" '.pr.key as $pr | ($pr | sub("#[0-9]+$"; "")) as $repo
		| if .proposal.action == "issue.follow-ups" then
			[{kind: "issue", target: $repo, title: .proposal.issue.title, body: $text},
				{kind: "comment", target: $pr, body: $link}]
		else [{kind: "comment", target: $pr, body: $text}]
			+ (if (.proposal.reviewers // []) == [] then []
			else [{kind: "review-request", target: $pr, reviewers: .proposal.reviewers}] end)
		end' "$1"
}

# Prints the revision of the proposal in <file> whose preview is <preview> (shepherd_preview's): the SHA-256, in hex,
# of what approving it posts and where, as whom: the compact JSON, keys sorted, of {account, action, id, posts (the
# preview), pr (its key)}. An edit changes it; approve --revision posts only while it is the same.
shepherd_revision() { # <file> <preview-json>
	# shellcheck disable=SC2016 # $v is a jq variable
	jq -cS --argjson v "$2" '{account: {host: .account.host, user: .account.user}, action: .proposal.action, id,
		posts: $v, pr: .pr.key}' "$1" | dash_sha256 /dev/stdin
}

# The exit code of approve --revision when the draft is not the one shown: nothing posted.
SHEPHERD_CHANGED=7

# Prints the PR's comments (GitHub's REST issue comments), every page, as one JSON array.
shepherd_comments() { # <api-host> <owner> <repo> <N>
	gh api --hostname "$1" --paginate "repos/$2/$3/issues/$4/comments?per_page=100" 2>/dev/null | jq -cs 'add // []' ||
		{
			echo "Error: could not read the comments of $2/$3#$4 (check gh auth and network)" >&2
			return 1
		}
}

# POSTs <json> to <path> on <api-host> and prints GitHub's answer. Fails (1) with a message.
shepherd_post() { # <api-host> <path> <json>
	gh api --hostname "$1" -X POST "$2" --input - <<<"$3" || {
		echo "Error: could not post to $2 on $1" >&2
		return 1
	}
}

# Posts <text> as a comment on the PR (resolve_target's) and prints its URL.
shepherd_comment() { # <text>
	shepherd_post "$GH_API_HOST" "repos/$OWNER/$REPO/issues/$PR_NUM/comments" "$(jq -nc --arg b "$1" '{body: $b}')" |
		jq -re '.html_url // empty'
}

# Prints the URL of the PR's comment that carries the marker of the proposal <id> and was posted by <me>, the account
# that posts it (an earlier approve's), or nothing: a comment by another account that carries it is not one.
shepherd_posted() { # <comments-json> <id> <me>
	# shellcheck disable=SC2016 # $m and $me are jq variables
	jq -r --arg m "$SHEPHERD_MARKER$2 -->" --arg me "$3" '[.[] | select(((.body // "") | contains($m))
		and ((.user.login // "") | ascii_downcase) == ($me | ascii_downcase))][0].html_url // empty' <<<"$1"
}

# Refuses (1), saying so, when a reviewer the proposal in <file> re-requests is not on the PR: not among <facts>'
# involved (shepherd_facts).
shepherd_reviewers_on_pr() { # <file> <facts-json>
	local off
	off=$(jq -r --argjson f "$2" '(.proposal.reviewers // []) - $f.involved | join(", ")' "$1") || return 1
	[[ -z "$off" ]] && return 0
	echo "Refused: a nudge re-requests only reviewers already on the PR; not $off" >&2
	return 1
}

# The executors, one per action: shepherd_apply_<action, . and - as _> <file> <comments-json> <preview-json>. Each
# posts the steps of the preview (shepherd_preview's, rendered once by shepherd_execute), as the account in use
# (shepherd_use_account), and prints its result as JSON. The PR's comments come in: a comment that already carries the
# proposal's marker was posted by an earlier approve (not posted again).

# comment.loop-check: a comment on the PR.
shepherd_apply_comment_loop_check() { # <file> <comments-json> <preview-json>
	shepherd_apply_comment "$1" "$2" "$3"
}

# comment.nudge: a comment on the PR (kept in the proposal at once), then a review re-requested from its reviewers,
# unless an earlier approve did. The PR is read again just before that request: each reviewer must still be on it
# (shepherd_reviewers_on_pr), else nothing is requested, and the proposal stays pending.
shepherd_apply_comment_nudge() { # <file> <comments-json> <preview-json>
	local result reviewers view facts
	result=$(shepherd_apply_comment "$1" "$2" "$3") || return 1
	# shellcheck disable=SC2016 # $u is a jq variable
	shepherd_update "$1" pending '.result.comment_url = $u' --arg u "$(jq -r .comment_url <<<"$result")" || return 1
	reviewers=$(jq -c '[.[] | select(.kind == "review-request") | .reviewers[]]' <<<"$3")
	if [[ "$reviewers" != "[]" && "$(jq -r '.result.reviewers_requested // false' "$1")" != true ]]; then
		view=$(shepherd_pr_view "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") &&
			facts=$(shepherd_facts_json "$view" "$(jq -r .account.user "$1")") || return 1
		if ! shepherd_reviewers_on_pr "$1" "$facts"; then
			echo "The comment is on the PR ($(jq -r .comment_url <<<"$result")); no review requested. The proposal" \
				"stays pending: reject it, or approve it again once the reviewers are on the PR." >&2
			return 1
		fi
		shepherd_post "$GH_API_HOST" "repos/$OWNER/$REPO/pulls/$PR_NUM/requested_reviewers" \
			"$(jq -nc --argjson r "$reviewers" '{reviewers: $r}')" >/dev/null || return 1
		result=$(jq -c --argjson r "$reviewers" '. + {reviewers_requested: true, reviewers: $r}' <<<"$result")
	fi
	printf '%s\n' "$result"
}

# The comment of <file>, the preview's, unless the PR has it already, posted by the account (shepherd_posted):
# {comment_url, posted}.
shepherd_apply_comment() { # <file> <comments-json> <preview-json>
	local url
	url=$(shepherd_posted "$2" "$(jq -r .id "$1")" "$(jq -r .account.user "$1")")
	if [[ -n "$url" ]]; then
		jq -nc --arg u "$url" '{comment_url: $u, posted: false}'
		return 0
	fi
	url=$(shepherd_comment "$(jq -r '[.[] | select(.kind == "comment")][0].body' <<<"$3")") || return 1
	jq -nc --arg u "$url" '{comment_url: $u, posted: true}'
}

# issue.follow-ups: the PR's follow-up issue, then a comment on the PR that links it. The issue is the one an earlier
# approve saved in the proposal, else one this account opened with the same title and the proposal's marker: this
# proposal's, opened by an approve that stopped. Else a new one, with the preview's title and body, exactly as the
# preview shows it: never an edit of another issue. So when the PR has a follow-up issue already (followups_find in
# lib/followups.sh: the one its rounds recorded, whoever opened it, or this account's), nothing is posted: the rounds
# file their Later items there. The comment is the preview's: its placeholder (SHEPHERD_ISSUE_URL) becomes the
# issue's URL.
shepherd_apply_issue_follow_ups() { # <file> <comments-json> <preview-json>
	local file=$1 id marker title url me issues answer text comment issue reviews records known
	id=$(jq -r .id "$file")
	marker="$SHEPHERD_MARKER$id -->"
	title=$(jq -r '[.[] | select(.kind == "issue")][0].title' <<<"$3")
	me=$(jq -r .account.user "$file")
	url=$(jq -r '.result.issue_url // empty' "$file")
	if [[ -z "$url" ]]; then
		issues=$(gh api --hostname "$GH_API_HOST" \
			"repos/$OWNER/$REPO/issues?state=all&creator=$me&sort=created&direction=desc&per_page=100" 2>/dev/null) || {
			echo "Error: could not read the issues of $OWNER/$REPO (check gh auth and network)" >&2
			return 1
		}
		url=$(jq -r --arg t "$title" --arg m "$marker" '[.[] | select(.pull_request == null and .title == $t
			and ((.body // "") | contains($m)))][0].html_url // empty' <<<"$issues")
	fi
	if [[ -z "$url" ]]; then
		if ! reviews=$(fetch_reviews "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") ||
			! records=$(round_records "$GH_HOST_NAME" "$OWNER" "$REPO" "$PR_NUM" "$me" <<<"$reviews"); then
			echo "Error: could not read the rounds of the PR, so its follow-up issue could not be looked for" >&2
			return 1
		fi
		known=$(jq -r -L "${LIB_DIR:?}" 'include "records"; follow_up_issue.number // empty' <<<"$records") || known=""
		issue=$(followups_find "$GH_API_HOST" "$OWNER" "$REPO" "$(jq -r .pr.key "$file")" "$me" "$known") || return 1
		if [[ -n "$issue" ]]; then
			echo "Not posted: the PR has a follow-up issue now, $(jq -r .html_url <<<"$issue"), which this proposal" \
				"would not edit: its rounds file their Later items there. Reject it (gh pr-review shepherd reject $id)." >&2
			return 1
		fi
	fi
	if [[ -z "$url" ]]; then
		answer=$(shepherd_post "$GH_API_HOST" "repos/$OWNER/$REPO/issues" \
			"$(jq -c --arg t "$title" '{title: $t, body: [.[] | select(.kind == "issue")][0].body}' <<<"$3")") || return 1
		url=$(jq -r '.html_url // empty' <<<"$answer")
		[[ -n "$url" ]] || {
			echo "Error: GitHub gave no URL for the new issue" >&2
			return 1
		}
	fi
	# Kept at once: an approve that stops here finds the issue again.
	# shellcheck disable=SC2016 # $u is a jq variable
	shepherd_update "$file" pending '.result.issue_url = $u' --arg u "$url" || return 1
	comment=$(shepherd_posted "$2" "$id" "$me")
	if [[ -z "$comment" ]]; then
		# shellcheck disable=SC2016 # $p and $u are jq variables
		text=$(jq -r --arg p "$SHEPHERD_ISSUE_URL" --arg u "$url" \
			'[.[] | select(.kind == "comment")][0].body | split($p) | join($u)' <<<"$3") || return 1
		comment=$(shepherd_comment "$text") || return 1
	fi
	jq -nc --arg i "$url" --arg c "$comment" '{issue_url: $i, comment_url: $c}'
}

# Marks the proposal in <file> stale, with <why>, and says to run the shepherd again.
shepherd_stale() { # <file> <why>
	# shellcheck disable=SC2016 # $at and $w are jq variables
	shepherd_update "$1" pending '.state = "stale" | .stale_reason = $w | .decided_at = $at' --arg w "$2" || true
	echo "Not posted: $2. The proposal is stale: run gh pr-review shepherd --pr $(jq -r .pr.url "$1") again." >&2
	return 1
}

# The hard limits, which no policy changes, checked on GitHub just before an action is applied: an action of the
# catalog with an executor; a nudge re-requests only people already on the PR (<facts>' involved; checked again just
# before the request: shepherd_apply_comment_nudge); and no new shepherd comment within
# shepherd.min_days_between_comments of the last one on the PR (any id: its marker in <comments>), unless <posted> (the
# proposal's own comment is on the PR already, by an earlier approve: nothing new is commented). Never merge, push,
# dismiss, approve or close: no executor does. Fails (1) saying which limit holds.
shepherd_limits() { # <file> <facts-json> <comments-json> [<posted: its comment's URL>]
	local action days last
	action=$(jq -r .proposal.action "$1")
	# shellcheck disable=SC2016 # $a is a jq variable
	if ! jq -en -L "${LIB_DIR:?}" --arg a "$action" 'include "shepherd"; shepherd_catalog | has($a)' >/dev/null ||
		! declare -F "shepherd_apply_$(tr '.-' '__' <<<"$action")" >/dev/null; then
		echo "Refused: $action is not an action the shepherd applies" >&2
		return 1
	fi
	shepherd_reviewers_on_pr "$1" "$2" || return 1
	[[ -z "${4:-}" ]] || return 0
	days=$(shepherd_config_int min_days_between_comments 3) || return 1
	last=$(jq -r --arg m "$SHEPHERD_MARKER" '[.[] | select((.body // "") | contains($m)) | .created_at] | sort | last // empty' \
		<<<"$3")
	if [[ -n "$last" ]] && jq -en --arg l "$last" --argjson d "$days" '(now - ($l | fromdateiso8601)) < $d * 86400' \
		>/dev/null; then
		echo "Refused: the last shepherd comment on the PR is from $last, less than $days days ago" \
			"(shepherd.min_days_between_comments). The proposal stays pending." >&2
		return 1
	fi
}

# Releases the PR's lock that shepherd_execute took.
shepherd_execute_exit() {
	[[ -z "${SHEPHERD_PR_LOCK:-}" ]] || lock_release "$SHEPHERD_PR_LOCK" || true
	SHEPHERD_PR_LOCK=""
}

# Fails with SHEPHERD_CHANGED, saying so, when <revision> is given and is not the revision of the proposal in <file>
# whose preview is <preview>.
shepherd_same_revision() { # <file> <preview-json> <revision>
	local now
	[[ -n "$3" ]] || return 0
	now=$(shepherd_revision "$1" "$2") || return 1
	[[ "$now" == "$3" ]] && return 0
	echo "Not posted: the draft changed since it was shown (its revision is $now now, not $3): read it again" \
		"(gh pr-review shepherd inbox) before you approve it." >&2
	return "$SHEPHERD_CHANGED"
}

# Applies the pending proposal in <file>, the one executor (approve's, and the policy's): under the PR's lock, renders
# what it posts once (shepherd_preview) and, given a <revision>, posts nothing unless it is that preview's
# (SHEPHERD_CHANGED, before any write or GitHub call); then, as the account that listed the PR (host-aware), checks that
# the PR is open and its change key (head, rounds, latest human review) still the proposal's (else stale, nothing
# posted), and the hard limits (shepherd_limits). A text whose marker is already on the PR is not posted again. Marks it
# applied with its result, and logs it (shepherd_log). none posts nothing. Runs in a subshell: the account's token
# stays in it.
shepherd_execute() { # <file> [<revision>]
	local file=$1 want=${2:-} action dir view facts ckey comments result preview
	action=$(jq -r .proposal.action "$file")
	if [[ "$action" != none ]]; then
		resolve_target "$(jq -r .pr.url "$file")"
		dir=$(shepherd_pr_dir "$file")
		trap shepherd_execute_exit EXIT
		lock_take "$dir/lock" "review of this PR" || {
			echo "Not posted: a review of the PR is running; approve it once it ends." >&2
			return 1
		}
		SHEPHERD_PR_LOCK="$dir/lock"
		if [[ "$(jq -r .state "$file")" != pending ]]; then
			echo "Not posted: the proposal is $(jq -r .state "$file") now." >&2
			return 1
		fi
		preview=$(shepherd_preview "$file") || return 1
		shepherd_same_revision "$file" "$preview" "$want" || return $?
		shepherd_use_account "$GH_API_HOST" "$(jq -r .account.user "$file")" || return 1
		view=$(shepherd_pr_view "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") || return 1
		facts=$(shepherd_facts_json "$view" "$(jq -r .account.user "$file")") || return 1
		if [[ "$(jq -r .state <<<"$facts")" != OPEN ]]; then
			shepherd_stale "$file" "the PR is $(jq -r '.state | ascii_downcase' <<<"$facts")"
			return 1
		fi
		ckey=$(shepherd_key_now "$facts" "$view" "$(jq -r .account.user "$file")") || {
			echo "Not posted: could not read the rounds of the PR (check gh auth and network)." >&2
			return 1
		}
		# shellcheck disable=SC2016 # $k is a jq variable
		if ! jq -e -L "${LIB_DIR:?}" --argjson k "$ckey" 'include "shepherd"; shepherd_same_key(.change_key; $k)' \
			"$file" >/dev/null; then
			shepherd_stale "$file" "the PR changed since the proposal ($(jq -r -L "$LIB_DIR" --argjson k "$ckey" \
				'include "shepherd"; shepherd_key_changes(.change_key; $k)' "$file"))"
			return 1
		fi
		comments=$(shepherd_comments "$GH_API_HOST" "$OWNER" "$REPO" "$PR_NUM") || return 1
		# Its comment posted already by an earlier approve: not posted again, so the interval between comments is not
		# checked; every other limit is.
		shepherd_limits "$file" "$facts" "$comments" \
			"$(shepherd_posted "$comments" "$(jq -r .id "$file")" "$(jq -r .account.user "$file")")" || return 1
		result=$("shepherd_apply_$(tr '.-' '__' <<<"$action")" "$file" "$comments" "$preview") || return 1
	else
		shepherd_same_revision "$file" "[]" "$want" || return $?
		result='{"posted": false}'
	fi
	# shellcheck disable=SC2016 # $at and $r are jq variables
	shepherd_update "$file" pending '.state = "applied" | .applied_at = $at | .decided_at = $at
		| .result = ((.result // {}) + $r)' --argjson r "$result" || return 1
	shepherd_log "$file"
	shepherd_execute_exit
	trap - EXIT
	printf '%s\n' "$result"
}

# Prints what approving the proposal in <file> does, and the exact texts: its preview's (shepherd_preview).
shepherd_show() { # <file>
	local action preview
	action=$(jq -r .proposal.action "$1")
	jq -r '"Proposal \(.id): \(.proposal.action) on \(.pr.key) (\(.pr.url))",
		"  as      \(.account.user) on \(.account.host)",
		"  why     \(.proposal.reason)"' "$1"
	case "$action" in
	comment.loop-check) echo "  posts   a comment on the PR" ;;
	comment.nudge)
		echo "  posts   a comment on the PR$(jq -r '.proposal.reviewers // [] | if . == [] then "" else
			", then re-requests a review from \(join(", "))" end' "$1")"
		;;
	issue.follow-ups)
		jq -r '"  posts   an issue in \(.pr.owner)/\(.pr.repo), \"\(.proposal.issue.title)\", then a comment on the PR that links it (nothing when the PR has a follow-up issue)"' "$1"
		;;
	none) echo "  posts   nothing" ;;
	esac
	[[ "$action" == none ]] && return 0
	preview=$(shepherd_preview "$1") || return 1
	jq -r '.[] | select(.kind != "review-request")
		| "──────── \(if .kind == "issue" then "the issue in \(.target): \(.title)" else "a comment on \(.target)" end) ────────",
		.body' <<<"$preview"
	echo "──────────────────────"
}

cmd_shepherd_approve() {
	local id="" yes=false revision="" file state answer result rc=0
	while [[ $# -gt 0 ]]; do
		case "$1" in
		-y | --yes) yes=true ;;
		--revision)
			[[ $# -ge 2 && -n "$2" ]] || {
				echo "Error: --revision requires a revision (inbox --json gives each draft's)" >&2
				return 1
			}
			revision=$2
			shift
			;;
		-*)
			echo "Unknown option for shepherd approve: $1" >&2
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
		echo "Usage: gh pr-review shepherd approve <id> [--revision <revision>] [-y]" >&2
		return 1
	}
	file=$(shepherd_find "$id") || return 1
	state=$(jq -r .state "$file")
	if [[ "$state" == applied ]]; then
		echo "Already applied: $id $(jq -r '.result | [.issue_url, .comment_url] | map(strings) | join(" ")' "$file")"
		return 0
	fi
	if [[ "$state" != pending ]]; then
		echo "Error: the proposal is $state, not pending: $id" >&2
		return 1
	fi
	shepherd_show "$file" || return 1
	if [[ "$yes" != true ]]; then
		if [[ ! -t 0 ]]; then
			echo "Error: approve asks before it posts; without a terminal, pass -y" >&2
			return 1
		fi
		read -r -p "Post it? [y/N] " answer || answer=""
		if [[ "$answer" != [yY] && "$answer" != [yY][eE][sS] ]]; then
			echo "Not posted: $id is still pending."
			return 0
		fi
	fi
	result=$(shepherd_execute "$file" "$revision") || rc=$?
	[[ $rc != "$SHEPHERD_CHANGED" ]] || return "$SHEPHERD_CHANGED"
	[[ $rc == 0 ]] || return 1
	echo "Applied $id: $(jq -r '. as $r | ([$r.issue_url, $r.comment_url] | map(strings) | join(" "))
		+ (if $r.posted == false and $r.comment_url != null then " (already on the PR: not posted again)" else "" end)' \
		<<<"$result")"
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
	approve)
		shift
		cmd_shepherd_approve "$@"
		;;
	*)
		cmd_shepherd_run "$@"
		;;
	esac
}
