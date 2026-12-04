#!/usr/bin/env bash
# The `gh pr-review hold`, `unhold` and `lane` subcommands: the config's hold and lanes (status lists a held PR in its
# group, never as stale, and each PR's lane; the dashboard groups by lane). They read the config here, and leave the
# edits to the dashboard's binary (`gh-pr-review-dash config-edit`, dash/src/organize.rs): one implementation edits the
# config, under the lock the dashboard takes, keeping the rest of the file byte for byte. Functions only.

# What the config's hold and lanes must be: {pr, note, since} (note and since optional), and {name, prs, hold}.
# shellcheck disable=SC2016 # jq, not shell
ORGANIZE_SHAPE='def ostr: . == null or type == "string";
	(.hold | type == "array" and all(.[]; type == "object" and (.pr | type == "string") and (.note | ostr)
		and (.since | ostr)))
	and (.lanes | type == "array" and all(.[]; type == "object" and (.name | type == "string")
		and ((has("prs") | not) or (.prs | type == "array" and all(.[]; type == "string")))
		and (.hold | . == null or (type == "object" and (.note | ostr) and (.since | ostr)))))'

# Prints the config's hold and lanes as one JSON object, {hold, lanes} (each [] when missing), or fails (1) saying what
# is wrong with them. Read as the writer reads them (dash/src/organize.rs): from the one JSON document, a missing list
# empty, a null one wrong.
organize_config() {
	local file org
	file=$(config_file)
	[[ -e "$file" ]] || {
		echo '{"hold":[],"lanes":[]}'
		return 0
	}
	# One read: what it checks is what it prints.
	org=$(jq -sc "if length == 1 and (.[0] | type) == \"object\" then .[0]
		| {hold: (if has(\"hold\") then .hold else [] end), lanes: (if has(\"lanes\") then .lanes else [] end)}
		| if $ORGANIZE_SHAPE then . else \"shape\" end else \"not one\" end" "$file" 2>/dev/null) || org='"not one"'
	case "$org" in
	'"not one"')
		echo "Error: invalid config file (not one JSON object): $file" >&2
		return 1
		;;
	'"shape"')
		echo "Error: the config's hold must be a list of {\"pr\": <key>, \"note\": <text>, \"since\": <day>} and its" \
			"lanes a list of {\"name\": <name>, \"prs\": [<key>, …], \"hold\": {…}}: $file" >&2
		return 1
		;;
	*) printf '%s\n' "$org" ;;
	esac
}

# A PR number without its leading zeros (0 for zeros only): the number as GitHub and status write it.
organize_number() { # <digits>
	local n=${1#"${1%%[!0]*}"}
	printf '%s\n' "${n:-0}"
}

# Prints the key of a PR as status prints it, host/owner/repo#N (the host as host_key gives it), from a PR's URL (any
# page of it: /files, a comment's #anchor, as resolve_target takes it), a key, or a bare number inside a clone
# (resolve_target: gh repo view), or fails (1) saying why.
organize_key() { # <URL | key | number>
	local h o r n
	if [[ "$1" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+)([/?#].*)?$ ]] ||
		[[ "$1" =~ ^([^/[:space:]]+)/([^/[:space:]]+)/([^/#[:space:]]+)#([0-9]+)$ ]]; then
		h=${BASH_REMATCH[1]} o=${BASH_REMATCH[2]} r=${BASH_REMATCH[3]} n=$(organize_number "${BASH_REMATCH[4]}")
		h=$(host_key "$h") || {
			echo "Error: not a host: $h" >&2
			return 1
		}
		printf '%s/%s/%s#%s\n' "$h" "$o" "$r" "$n"
	elif [[ "$1" =~ ^[0-9]+$ ]]; then
		(
			resolve_target "$(organize_number "$1")"
			printf '%s/%s/%s#%s\n' "$(host_key "$GH_HOST_NAME")" "$OWNER" "$REPO" "$PR_NUM"
		)
	else
		echo "Error: expected a PR URL, a key (host/owner/repo#N) or a PR number, got: $1" >&2
		return 1
	fi
}

# Runs the edit: the dashboard's binary (dash_tool_bin), `config-edit [--note <text>] -- <op> <arg>...`, its lines on
# stdout. Its status: 0 done, 1 the config could not be edited or no such lane, 2 usage.
organize_edit() { # [--note <text>] <op> <arg>...
	local bin opts=()
	if [[ "${1:-}" == --note ]]; then
		opts=(--note "$2")
		shift 2
	fi
	bin=$(dash_tool_bin) || return 1
	"$bin" config-edit ${opts[@]+"${opts[@]}"} -- "$@"
}

# The keys of the PRs given (organize_key), one per line, or fails (1) on the first that is not a PR.
organize_keys() { # <PR>...
	local arg
	for arg in "$@"; do
		organize_key "$arg" || return 1
	done
}

# The hold subcommand: the usage says its options.
cmd_hold() {
	local as_json=false note="" noted=false prs=() keys org
	local usage="Usage: gh pr-review hold [--json] | hold <PR>... [--note <text>]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			as_json=true
			shift
			;;
		--note)
			[[ $# -ge 2 ]] || {
				echo "Error: --note requires a text" >&2
				return 2
			}
			note=$2 noted=true
			shift 2
			;;
		-h | --help)
			echo "$usage"
			echo "Without a PR: the PRs and the lanes on hold. With PRs (URLs, keys host/owner/repo#N, or numbers in a"
			echo "clone): puts them on hold, in the config's hold. A held PR stays listed (status lists it last), and is"
			echo "never hidden as stale; the shepherd leaves it. --note: why, which replaces a held PR's note."
			echo "gh pr-review unhold <PR>... takes PRs off hold; gh pr-review lane hold <lane> holds a whole lane."
			return 0
			;;
		-*)
			echo "Unknown option for hold: $1" >&2
			echo "$usage" >&2
			return 2
			;;
		*)
			prs+=("$1")
			shift
			;;
		esac
	done
	if [[ ${#prs[@]} -eq 0 ]]; then
		[[ "$noted" == false ]] || {
			echo "Error: --note goes with the PRs to put on hold" >&2
			return 2
		}
		org=$(organize_config) || return 1
		if [[ "$as_json" == true ]]; then
			jq '{hold, lanes: [.lanes[] | select(.hold != null) | {name, hold, prs: (.prs // [])}]}' <<<"$org"
		else
			jq -r 'def when($k; $text): if .[$k] then $text else "" end;
				(.hold[] | "\(.pr)" + when("since"; "  since \(.since)") + when("note"; "  \(.note)")),
				(.lanes[] | select(.hold != null) | "lane \(.name) (\(.prs // [] | length) PRs)"
					+ "\(if .hold.since then "  since \(.hold.since)" else "" end)"
					+ "\(if .hold.note then "  \(.hold.note)" else "" end)")' <<<"$org"
		fi
		return 0
	fi
	[[ "$as_json" == false ]] || {
		echo "Error: --json lists the holds: no PR with it" >&2
		return 2
	}
	keys=$(organize_keys "${prs[@]}") || return 1
	# shellcheck disable=SC2046 # keys: one word each (host/owner/repo#N, no space)
	if [[ "$noted" == true ]]; then
		organize_edit --note "$note" hold $(printf '%s\n' "$keys")
	else
		organize_edit hold $(printf '%s\n' "$keys")
	fi
}

# The unhold subcommand.
cmd_unhold() {
	local keys
	if [[ $# -eq 0 || "${1:-}" == -h || "${1:-}" == --help ]]; then
		echo "Usage: gh pr-review unhold <PR>...: takes PRs off hold (a held lane: gh pr-review lane unhold <lane>)"
		[[ $# -gt 0 ]] || return 2
		return 0
	fi
	keys=$(organize_keys "$@") || return 1
	# shellcheck disable=SC2046 # keys: one word each
	organize_edit unhold $(printf '%s\n' "$keys")
}

# The lane subcommand.
cmd_lane() {
	local op org keys note="" noted=false
	local usage="Usage: gh pr-review lane [--json] | lane set <lane> <PR>... | lane unset <PR>... | lane new <lane>
       | lane rename <lane> <new-name> | lane delete <lane> | lane move <lane> <position>
       | lane hold <lane> [--note <text>] | lane unhold <lane>"
	op=${1:-}
	case "$op" in
	"" | --json)
		[[ $# -le 1 ]] || {
			echo "$usage" >&2
			return 2
		}
		org=$(organize_config) || return 1
		if [[ "$op" == --json ]]; then
			jq '.lanes | map({name, prs: (.prs // []), hold})' <<<"$org"
		else
			jq -r '.lanes[] | .name + (if .hold then "  on hold" + (if .hold.note then ": \(.hold.note)" else "" end)
				else "" end),
				(.prs // [] | .[] | "  \(.)")' <<<"$org"
		fi
		return 0
		;;
	-h | --help)
		echo "$usage"
		echo "Lanes group PRs from any repository, a PR in one lane at most (set moves it), in your order: the"
		echo "config's lanes, which status --json gives each PR (lane) and the dashboard groups by. A PR: its URL, its"
		echo "key (host/owner/repo#N) or a number in a clone; a lane: its name, in any case. hold puts every PR of"
		echo "the lane on hold, and those added later. Without arguments: the lanes and their PRs."
		return 0
		;;
	esac
	shift
	case "$op" in
	set)
		[[ $# -ge 2 ]] || {
			echo "Error: lane set takes a lane and PRs" >&2
			return 2
		}
		local lane=$1
		shift
		keys=$(organize_keys "$@") || return 1
		# shellcheck disable=SC2046 # keys: one word each
		organize_edit lane-set "$lane" $(printf '%s\n' "$keys")
		;;
	unset)
		[[ $# -ge 1 ]] || {
			echo "Error: lane unset takes PRs" >&2
			return 2
		}
		keys=$(organize_keys "$@") || return 1
		# shellcheck disable=SC2046 # keys: one word each
		organize_edit lane-unset $(printf '%s\n' "$keys")
		;;
	new | delete | unhold)
		[[ $# -eq 1 ]] || {
			echo "Error: lane $op takes a lane" >&2
			return 2
		}
		organize_edit "lane-$op" "$1"
		;;
	rename | move)
		[[ $# -eq 2 ]] || {
			echo "Error: lane $op takes a lane and $([[ $op == rename ]] && echo "its new name" || echo "a position")" >&2
			return 2
		}
		organize_edit "lane-$op" "$1" "$2"
		;;
	hold)
		local args=()
		while [[ $# -gt 0 ]]; do
			if [[ "$1" == --note && $# -ge 2 ]]; then
				note=$2 noted=true
				shift 2
			elif [[ "$1" == -- ]]; then
				shift
				args+=("$@")
				break
			else
				args+=("$1")
				shift
			fi
		done
		[[ ${#args[@]} -eq 1 ]] || {
			echo "Error: lane hold takes a lane, and --note <text>" >&2
			return 2
		}
		if [[ "$noted" == true ]]; then
			organize_edit --note "$note" lane-hold "${args[0]}"
		else
			organize_edit lane-hold "${args[0]}"
		fi
		;;
	*)
		echo "Unknown lane command: $op" >&2
		echo "$usage" >&2
		return 2
		;;
	esac
}
