#!/usr/bin/env bash
# The PR's follow-up issue: one issue per PR that holds the findings that can wait (a review's Later items, the
# shepherd's issue.follow-ups). Both write it through here, with one identity: a hidden marker for the PR in the
# issue's body, and a hidden key per item (its finding ID), so neither opens a second issue nor adds an item twice.
# Functions only. Uses config_get (lib/config.sh) and LIB_DIR.

# The hidden line that marks a PR's follow-up issue, in its body: found again by it, never opened twice.
followups_marker() { # <pr-key: host/owner/repo#N>, in any case: the marker has it in lowercase
	printf '<!-- gh-pr-review:follow-ups %s -->' "$(tr '[:upper:]' '[:lower:]' <<<"$1")"
}

# Prints on, or off, for the PR whose key is <pr-key> (host/owner/repo#N): off when the config's follow_up_issues is
# false, or an object whose off list (patterns as the ignore list's: owner/repo, owner/* or owner/repo#N, each with an
# optional host/) names the PR. Fails, with a message, on a value it cannot read.
followups_setting() { # <pr-key>
	local conf
	conf=$(config_get '.follow_up_issues' 'true') || return 1
	jq -r -L "$LIB_DIR" --arg key "$1" 'include "status";
		if . == true then "on" elif . == false then "off"
		elif type == "object" and ((.off // []) | type == "array" and all(.[]; type == "string")) then
			(.off // []) as $off | if $key | status_ignored($off) then "off" else "on" end
		else error("bad") end' <<<"$conf" 2>/dev/null || {
		echo "Error: the config's follow_up_issues must be true, false or {\"off\": [patterns]}: $(config_file)" >&2
		return 1
	}
}

# The text on stdin, each checklist item that starts with a finding ID in bold ("- [ ] **L3** …", "- [x] **F2** …")
# given its hidden key at the end, unless it has one: the key that keeps the item from being added twice.
followups_key_lines() {
	awk '
		/<!-- gh-pr-review:item [A-Z][0-9]+ -->[ \t]*$/ { print; next }
		match($0, /^[ \t]*[-*] \[[ xX]\] \*\*[A-Z][0-9]+\*\*/) {
			# "- [ ] **L3**" -> "L3"
			id = substr($0, RSTART, RLENGTH)
			sub(/\*\*$/, "", id)
			sub(/^.*\*\*/, "", id)
			sub(/[ \t]+$/, "")
			print $0 " <!-- gh-pr-review:item " id " -->"
			next
		}
		{ print }'
}

# One Later item as a line of the issue: a checkbox, its ID, location, title, and severity, origin and round, then its
# hidden key.
followups_lines() { # <items-json: [{id, severity, file, line, title, origin, round}]>
	jq -r '.[] | select(.id | type == "string")
		| "- [ ] **\(.id)**"
			+ (if (.file | type) == "string" then " · `\(.file)\(if .line then ":\(.line)" else "" end)`" else "" end)
			+ " — \(.title // "(no title)")"
			+ " _(\([.severity, .origin, (if .round then "round \(.round)" else null end)] | map(strings) | join(" · ")))_"' \
		<<<"$1" | followups_key_lines
}

# The body of a new follow-up issue a review opens: the marker, what it is, and the items.
followups_body() { # <pr-key> <pr-number> <items-json>
	printf '%s\n' "$(followups_marker "$1")"
	printf 'Problems gh-pr-review found while reviewing #%s that the PR did not introduce, or that lie outside what a ' "$2"
	printf 'later round of it changed. They do not block #%s: each one can be fixed on its own.\n\n' "$2"
	followups_lines "$3"
}

# Prints the PR's open follow-up issue (GitHub's REST issue), or nothing: <known> (a number: the one the PR's rounds
# last recorded, or the shepherd's earlier approve, or "") while it is open, has the marker and was opened by <me>;
# else the newest open issue of <me>'s with the marker. Fails, with a message, when GitHub cannot list the issues: an
# unknown answer is not "none", and would open a second one.
followups_find() { # <api-host> <owner> <repo> <pr-key> <me> <known>
	local marker json
	marker=$(followups_marker "$4")
	if [[ "$6" =~ ^[0-9]+$ ]] &&
		json=$(gh api --hostname "$1" "repos/$2/$3/issues/$6" 2>/dev/null) &&
		jq -e --arg m "$marker" --arg me "$5" '.state == "open" and .pull_request == null
			and ((.user.login // "") | ascii_downcase) == ($me | ascii_downcase) and ((.body // "") | contains($m))' \
			<<<"$json" >/dev/null 2>&1; then
		jq -c . <<<"$json"
		return 0
	fi
	if ! json=$(gh api --hostname "$1" --paginate \
		"repos/$2/$3/issues?state=open&creator=$5&sort=created&direction=desc&per_page=100" 2>/dev/null) ||
		! json=$(jq -cs 'add // [] | if type == "array" then . else error("not a list") end' <<<"$json" 2>/dev/null); then
		echo "Error: could not read the open issues of $2/$3, so the PR's follow-up issue could not be found" >&2
		return 1
	fi
	jq -c --arg m "$marker" '[.[] | select(.pull_request == null and ((.body // "") | contains($m)))][0] // empty' \
		<<<"$json"
}

# Adds to <issue> (followups_find's) the checklist items of <text> (followups_key_lines) whose key it does not hold
# yet, and prints how many it added. An item without a key is always added. Fails, with a message, when GitHub does
# not take the edit.
followups_add() { # <api-host> <owner> <repo> <issue-json> <text>
	local body lines n
	body=$(jq -r '.body // ""' <<<"$4")
	lines=$(followups_key_lines <<<"$5" | jq -Rr --arg b "$body" 'select(test("^\\s*[-*] \\[[ xX]\\] "))
		| select(([capture("<!-- gh-pr-review:item (?<k>[A-Z][0-9]+) -->\\s*$").k] | first) as $k
			| $k == null or ($b | contains("<!-- gh-pr-review:item \($k) -->") | not))')
	if [[ -z "$lines" ]]; then
		echo 0
		return 0
	fi
	n=$(grep -c '' <<<"$lines")
	jq -n --arg b "$body" --arg l "$lines" '{body: (($b | sub("\\s+$"; "")) + "\n" + $l)}' |
		gh api --hostname "$1" --method PATCH "repos/$2/$3/issues/$(jq -r .number <<<"$4")" --input - >/dev/null 2>&1 || {
		echo "Error: GitHub did not take the new items of the follow-up issue $(jq -r .html_url <<<"$4")" >&2
		return 1
	}
	echo "$n"
}

# Files <items-json> (a review's Later items, each with an ID) in the PR's follow-up issue (followups_find, then
# followups_add), or opens it with them, and prints {number, url, added, created}. Fails, with a message, when GitHub
# cannot say which issue is the PR's, or does not take the change: nothing is then guessed.
followups_file() { # <api-host> <owner> <repo> <pr-number> <pr-key> <pr-title> <me> <known> <items-json>
	local host=$1 owner=$2 repo=$3 number=$4 key=$5 title=$6 me=$7 known=$8 items=$9 issue added answer body
	issue=$(followups_find "$host" "$owner" "$repo" "$key" "$me" "$known") || return 1
	if [[ -n "$issue" ]]; then
		added=$(followups_add "$host" "$owner" "$repo" "$issue" "$(followups_lines "$items")") || return 1
		jq -c --argjson n "$added" '{number, url: .html_url, added: $n, created: false}' <<<"$issue"
		return 0
	fi
	body=$(followups_body "$key" "$number" "$items")
	if ! answer=$(jq -n --arg t "Follow-ups from the review of #$number: $title" --arg b "$body" \
		'{title: ($t | .[0:250]), body: $b}' |
		gh api --hostname "$host" --method POST "repos/$owner/$repo/issues" --input - 2>/dev/null) ||
		! jq -e '(.number | type) == "number" and (.html_url | type) == "string"' <<<"$answer" >/dev/null 2>&1; then
		echo "Error: GitHub did not open the follow-up issue in $owner/$repo (are issues on there?)" >&2
		return 1
	fi
	jq -c --argjson n "$(jq length <<<"$items")" '{number, url: .html_url, added: $n, created: true}' <<<"$answer"
}
