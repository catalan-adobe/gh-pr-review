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
	gh pr view "$4" --repo "$1/$2/$3" \
		--json state,headRefOid,author,title,body,url,reviews,reviewRequests,comments 2>/dev/null || {
		echo "Error: could not read $2/$3#$4 (check gh auth and network)" >&2
		return 1
	}
}

# Prints the latest proposal of the PR whose folder is <pr-dir> (by creation), or nothing.
shepherd_last() { # <pr-dir>
	local f
	for f in "$1"/shepherd/*.json; do
		[[ -f "$f" ]] && jq -c 'select(type == "object" and .id != null)' "$f" 2>/dev/null
	done | jq -cs 'sort_by(.created_at, .id) | last // empty'
}

# Prints the PR's folder for a status entry (<key>: host/owner/repo#N).
shepherd_key_dir() { # <key>
	local k=$1 n
	n=${k##*#}
	k=${k%#*}
	pr_state_dir "${k%%/*}" "$(cut -d/ -f2 <<<"$k")" "$(cut -d/ -f3 <<<"$k")" "$n"
}

# Looks at one candidate (shepherd_candidates' {pr, why}), in a subshell of its own (the account's token stays in it):
# reads the PR with the account that listed it, and its change key. 10 when the key is its last proposal's (nothing
# changed since: printed). With <dry-run> true, prints what it would look at, and why. Else drafts the proposal
# (shepherd_propose). Fails (1) with a message.
shepherd_pr() { # <candidate-json> <dry-run> <model>
	local c=$1 url key api owner repo n account view facts ckey dir last
	url=$(jq -r .pr.url <<<"$c")
	key=$(jq -r .pr.key <<<"$c")
	account=$(jq -r .pr.account <<<"$c")
	if [[ ! "$url" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
		echo "Error: not a PR URL: $url" >&2
		return 1
	fi
	api=$(gh_api_host "${BASH_REMATCH[1]}")
	owner=${BASH_REMATCH[2]} repo=${BASH_REMATCH[3]} n=${BASH_REMATCH[4]}
	shepherd_use_account "$api" "$account" || return 1
	view=$(shepherd_pr_view "$api" "$owner" "$repo" "$n") || return 1
	# shellcheck disable=SC2016 # $me and $c are jq variables
	if ! facts=$(jq -c -L "${LIB_DIR:?}" --arg me "$account" 'include "shepherd"; shepherd_facts($me)' <<<"$view") ||
		! ckey=$(jq -c -L "$LIB_DIR" --argjson c "$c" 'include "shepherd"; shepherd_key($c.pr.label)' <<<"$facts"); then
		echo "Error: could not read $key" >&2
		return 1
	fi
	dir=$(shepherd_key_dir "$key") || return 1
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

# Not before step 4.
shepherd_propose() {
	echo "Error: not yet available" >&2
	return 1
}

cmd_shepherd_run() {
	# MODEL: the launcher's (--model, else GH_PR_REVIEW_MODEL, else the default), as a review's.
	# shellcheck disable=SC2153
	local only="" dry=false user="${GH_PR_REVIEW_USER:-}" model=$MODEL max status rc=0 cands c
	local looked=0 skipped=0 failed=0 left=0 code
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
			echo "       gh pr-review shepherd approve <id> [-y] | edit <id> | reject <id> [--reason <text>]"
			echo "Drafts the next move for the PRs that need one (Churning, Nit loop, a loop check that stops, Ready and"
			echo "waiting, Stale with your review requested): one model call per PR, one proposal each, which waits in"
			echo "the inbox for you to approve, edit or reject. Nothing is posted before you approve it. At most"
			echo "shepherd.max_prs_per_run PRs (default 5), your turn first; a PR unchanged since its last proposal is"
			echo "skipped. --dry-run lists the PRs it would look at, and why, with no model call. -u: one account's PRs."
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
	# The status of every account (or -u's), hidden PRs included: a stale one with my review requested is a candidate.
	status=$(cmd_status --json --all ${user:+-u "$user"}) || rc=$?
	if ! jq -e '.prs | type == "array"' <<<"$status" >/dev/null 2>&1; then
		echo "Error: could not read the status of your PRs (gh pr-review status says why)" >&2
		return 1
	fi
	[[ $rc == 0 ]] || echo "Warning: some accounts could not be read; the shepherd looks at the others' PRs" >&2
	# shellcheck disable=SC2016 # $only is a jq variable
	cands=$(jq -c -L "${LIB_DIR:?}" --arg only "$only" 'include "shepherd"; shepherd_candidates(now; $only)[]' \
		<<<"$status") || return 1
	if [[ -z "$cands" ]]; then
		if [[ -n "$only" ]]; then
			echo "Nothing for the shepherd on $only: it is not Churning, a Nit loop, stopped by the loop check, Ready" \
				"and waiting, or Stale with your review requested (or not among your PRs)."
		else
			echo "Nothing for the shepherd: no PR is Churning, a Nit loop, stopped by the loop check, Ready and" \
				"waiting, or Stale with your review requested."
		fi
		return 0
	fi
	[[ "$dry" == true ]] && echo "Dry run: no model call, nothing written. The PRs it would look at (at most $max):"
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
		*)
			looked=$((looked + 1))
			failed=$((failed + 1))
			;;
		esac
	done <<<"$cands"
	[[ $left == 0 ]] || echo "  … and $left more, after shepherd.max_prs_per_run ($max): the next run looks at them"
	if [[ "$dry" == true ]]; then
		echo "$looked to look at, $skipped unchanged since their last proposal."
	else
		echo "$looked looked at ($failed failed), $skipped unchanged since their last proposal." \
			"gh pr-review shepherd inbox lists the proposals."
	fi
	[[ $failed == 0 ]]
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
		cmd_shepherd_run "$@"
		;;
	esac
}
