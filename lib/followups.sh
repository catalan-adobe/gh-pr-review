#!/usr/bin/env bash
# The PR's follow-up issue: where a posted review's Later items go, the problems the PR did not introduce (or that lie
# outside what a later round changed). One issue per PR, opened by the first round that has a Later item, and added to
# by the next ones. Functions only. Uses config_get (lib/config.sh) and LIB_DIR.

# The hidden line that marks a PR's follow-up issue, in its body: found again by it, never opened twice.
followups_marker() { # <pr-key: host/owner/repo#N>
	printf '<!-- gh-pr-review:follow-ups %s -->' "$1"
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

# One Later item as a line of the issue: a checkbox, its ID, location, title, and severity, origin and round, then a
# hidden key (its ID) that keeps it from being added twice.
followups_lines() { # <items-json: [{id, severity, file, line, title, origin, round}]>
	jq -r '.[] | select(.id | type == "string")
		| "- [ ] **\(.id)**"
			+ (if (.file | type) == "string" then " · `\(.file)\(if .line then ":\(.line)" else "" end)`" else "" end)
			+ " — \(.title // "(no title)")"
			+ " _(\([.severity, .origin, (if .round then "round \(.round)" else null end)] | map(strings) | join(" · ")))_"
			+ " <!-- gh-pr-review:item \(.id) -->"' <<<"$1"
}

# The new issue's body: what it is, the marker, and the items.
followups_body() { # <pr-key> <pr-number> <items-json>
	printf '%s\n' "$(followups_marker "$1")"
	printf 'Problems gh-pr-review found while reviewing #%s that the PR did not introduce, or that lie outside what a ' "$2"
	printf 'later round of it changed. They do not block #%s: each one can be fixed on its own.\n\n' "$2"
	followups_lines "$3"
}

# Files <items-json> (Later items, each with an ID) in the PR's follow-up issue and prints {number, url, added,
# created}. The issue is <known> (a number, the one the PR's rounds last recorded, or "") when it is still open, has
# the marker and was opened by <me>; else the newest open issue of <me>'s with the marker; else a new one. An item
# already in the issue (its hidden key) is not added again, so a run that is repeated adds nothing twice. Fails, with a
# message, when GitHub cannot say which issue is the PR's, or does not take the change: nothing is then guessed.
followups_file() { # <api-host> <owner> <repo> <pr-number> <pr-key> <pr-title> <me> <known> <items-json>
	local host=$1 owner=$2 repo=$3 number=$4 key=$5 title=$6 me=$7 known=$8 items=$9 marker issue="" json lines
	local body added answer
	marker=$(followups_marker "$key")
	if [[ "$known" =~ ^[0-9]+$ ]] &&
		json=$(gh api --hostname "$host" "repos/$owner/$repo/issues/$known" 2>/dev/null) &&
		jq -e --arg m "$marker" --arg me "$me" '.state == "open" and .pull_request == null and .user.login == $me
			and ((.body // "") | contains($m))' <<<"$json" >/dev/null 2>&1; then
		issue=$json
	fi
	if [[ -z "$issue" ]]; then
		if ! json=$(gh api --hostname "$host" --paginate \
			"repos/$owner/$repo/issues?state=open&creator=$me&sort=created&direction=desc&per_page=100" 2>/dev/null) ||
			! json=$(jq -cs 'add // [] | if type == "array" then . else error("not a list") end' <<<"$json" 2>/dev/null); then
			echo "Error: could not read the open issues of $owner/$repo, so the follow-up issue could not be found" >&2
			return 1
		fi
		issue=$(jq -c --arg m "$marker" '[.[] | select(.pull_request == null and ((.body // "") | contains($m)))][0] // empty' \
			<<<"$json")
	fi
	if [[ -z "$issue" ]]; then
		body=$(followups_body "$key" "$number" "$items")
		if ! answer=$(jq -n --arg t "Follow-ups from the review of #$number: $title" --arg b "$body" \
			'{title: ($t | .[0:250]), body: $b}' |
			gh api --hostname "$host" --method POST "repos/$owner/$repo/issues" --input - 2>/dev/null) ||
			! jq -e '(.number | type) == "number" and (.html_url | type) == "string"' <<<"$answer" >/dev/null 2>&1; then
			echo "Error: GitHub did not open the follow-up issue in $owner/$repo (are issues on there?)" >&2
			return 1
		fi
		jq -c --argjson n "$(jq length <<<"$items")" '{number, url: .html_url, added: $n, created: true}' <<<"$answer"
		return 0
	fi
	# The items the issue does not hold yet, by their hidden key.
	items=$(jq -c --arg b "$(jq -r '.body // ""' <<<"$issue")" \
		'[.[] | select(.id | type == "string") | select(. as $i | $b | contains("<!-- gh-pr-review:item \($i.id) -->") | not)]' \
		<<<"$items")
	added=$(jq length <<<"$items")
	if [[ "$added" -gt 0 ]]; then
		lines=$(followups_lines "$items")
		body=$(jq -r '.body // "" | sub("\\s+$"; "")' <<<"$issue")$'\n'"$lines"
		jq -n --arg b "$body" '{body: $b}' |
			gh api --hostname "$host" --method PATCH "repos/$owner/$repo/issues/$(jq -r .number <<<"$issue")" \
				--input - >/dev/null 2>&1 || {
			echo "Error: GitHub did not take the new items of the follow-up issue $(jq -r .html_url <<<"$issue")" >&2
			return 1
		}
	fi
	jq -c --argjson n "$added" '{number, url: .html_url, added: $n, created: false}' <<<"$issue"
}
