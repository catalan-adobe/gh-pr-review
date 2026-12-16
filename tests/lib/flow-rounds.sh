#!/usr/bin/env bash
# Later reviews, marker round trips, and commit-bound posting.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

# ── round 2 and later
# Markers carry full commit IDs: anything else makes a full round.
H1=$(printf 'c1%.0s' {1..20}) H2=$(printf 'c2%.0s' {1..20}) B1=$(printf 'b1%.0s' {1..20})
add_round() { # <record-json> <markdown> -> one more posted round, in the REST reviews and in the discussion
	local n
	n=$(($(jq length "$stub/rest-reviews.json") + 1))
	jq -c --arg rec "$1" --arg md "$2" --argjson n "$n" '. + [{user: {login: "me", type: "User"}, state: "COMMENTED",
		commit_id: ($rec | fromjson | .head_sha), submitted_at: "2026-01-0\($n)T00:00:00Z",
		body: ("<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + $rec + " -->\n" + $md)}]' \
		"$stub/rest-reviews.json" >"$stub/r.tmp" && mv "$stub/r.tmp" "$stub/rest-reviews.json"
	jq -c --arg rec "$1" --arg md "$2" --argjson n "$n" '.reviews += [{author: {login: "me"}, state: "COMMENTED",
		submittedAt: "2026-01-0\($n)T00:00:00Z",
		body: ("<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + $rec + " -->\n" + $md)}]' \
		"$stub/discussion.json" >"$stub/d.tmp" && mv "$stub/d.tmp" "$stub/discussion.json"
}
session_file() { cat "$(prdir)"/*/context/"$1" 2>/dev/null; }
two_rounds() { # round 1 (F1, F2) and round 2 (F1 open, F2 fixed, F3 new), both Sound
	add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,"findings":[{"id":"F1","severity":"important","status":"new","first_round":1,"file":"a.js","line":3,"title":"thing breaks"},{"id":"F2","severity":"minor","status":"new","first_round":1,"file":"b.js","line":1,"title":"nit"}],"counts":{"open_blocking":1,"critical":0,"important":1,"minor":1}}' \
		$'### Approach\n\n**Approach:** Sound\n\n### Issues\n- round one'
	add_round '{"schema":1,"source":"model","round":2,"head_sha":"'"$H2"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,"findings":[{"id":"F1","severity":"important","status":"open","first_round":1,"file":"a.js","line":3,"title":"thing breaks"},{"id":"F2","severity":"minor","status":"fixed","first_round":1,"file":"b.js","line":1,"title":"nit"},{"id":"F3","severity":"critical","status":"new","first_round":2,"file":"c.js","line":9,"title":"data loss"}],"counts":{"open_blocking":2,"critical":1,"important":1,"minor":0}}' \
		$'### Approach\n\n**What it does:** x\n\n**Approach:** Sound\n\n### Issues\n- **F3 · `c.js:9`** — data loss'
}
round3=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **F3 · `c.js:9`** — still loses data.\n'
round3+=$'#### ⚠️ Important (Should Fix)\n- **`d.js:2`** — retry loop has no bound.\n\n**Ready to merge?** No\n\n'
round3+=$'```json findings\n[{"id":"F1","status":"fixed","severity":"important","file":"a.js","line":3,"title":"thing breaks","in_delta":false,"later":false},\n'
round3+=$' {"id":"F3","status":"open","severity":"critical","file":"c.js","line":9,"title":"data loss","in_delta":false,"later":false},\n'
round3+=$' {"id":null,"status":"new","severity":"important","file":"d.js","line":2,"title":"retry loop has no bound","in_delta":true,"later":false},\n'
round3+=$' {"id":null,"status":"new","severity":"minor","file":"e.js","line":5,"title":"old helper is slow","in_delta":false,"later":true}]\n```'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes'
run
expect "round 1: no Previous round section" '[[ $rc == 0 ]] && ! grep -q "## Previous round" "$stub/code-prompt.txt"'
expect "round 1: no previous verdict for the owner" '! grep -q "Your previous verdict" "$stub/owner-prompt.txt"'
expect "round 1: a full round, no progress line" '[[ $(jq -r ".mode, .mode_reason" <<<"$record" | paste -sd, -) == "full,no previous round" && $body != *"### Round "* ]]'

setup $'### Approach\n\n**Approach:** Sound' "$round3"
two_rounds
run
expect "round 3: incremental since round 2" '[[ $rc == 0 && $(jq -r ".round, .mode, .previous_head_sha" <<<"$record" | paste -sd, -) == "3,incremental,$H2" ]] && grep -q "mode: incremental since round 2" "$stub/out.log"'
expect "round 3: open IDs are mandatory, fixed ones only if back" 'grep -q "Every open ID listed is mandatory" "$stub/code-prompt.txt" && grep -q "Those are not mandatory: report one only if the problem is back" "$stub/code-prompt.txt"'
expect "round 3: the code prompt has the three rules" 'grep -q "## Previous round" "$stub/code-prompt.txt" && grep -q "Check every earlier finding" "$stub/code-prompt.txt" && grep -q "Review what changed since round 2 in full" "$stub/code-prompt.txt" && grep -q "Outside what changed, raise only Critical" "$stub/code-prompt.txt"'
expect "round 3: the diff since the previous head" 'grep -qF "git diff --stat $H2..head1" "$stub/code-prompt.txt" && grep -qF "git diff $H2..head1" "$stub/code-prompt.txt"'
expect "round 3: the later-round output format" 'grep -q "Fixed since the last round" "$stub/code-prompt.txt" && grep -q "\"id\": \"F3\" or null" "$stub/code-prompt.txt"'
expect "round 3: the findings block asks for a decline's reason" 'grep -qF "\"reason\": \"<the quoted reason>\" or null" "$stub/code-prompt.txt" && grep -qF "Quote it, in \`\"reason\"\`" "$stub/code-prompt.txt"'
expect "round 3: previous-findings.md lists the open findings first" '[[ $(session_file previous-findings.md | sed -n 1,2p) == "F1 · important · a.js:3 · thing breaks"$'"'"'\n'"'"'"F3 · critical · c.js:9 · data loss" ]]'
expect "round 3: then the fixed ones, to catch a regression" '[[ $(session_file previous-findings.md | sed -n 4,5p) == "Fixed in round 2 (report one only if the problem is back, as open):"$'"'"'\n'"'"'"F2 · minor · b.js:1 · nit" ]]'
expect "round 3: previous-review.md is round 2 without markers" '[[ $(session_file previous-review.md) == *"F3 · \`c.js:9\`"* && $(session_file previous-review.md) != *"<!--"* ]]'
expect "round 3: delta-files.txt" '[[ $(session_file delta-files.txt) == d.js ]]'
expect "round 3: statuses and IDs" '[[ $(jq -r "([.findings[] | .id + \":\" + .status] | join(\" \")), (.later | map(.id) | join(\" \")), .counts.open_blocking" <<<"$record" | paste -sd, -) == "F1:fixed F3:open F4:new,L1,2" ]]'
expect "round 3: a churning loop adds the next move" '[[ $body == *"loop: churning"*"**Next:** "* ]]'
expect "round 3: the progress line opens the body" '[[ $(sed -n 3p <<<"$body") == "### Round 3 · since round 2" && $(sed -n 4p <<<"$body") == "1 fixed · 1 still open · 1 new (1 in the new commits) · 1 for later · open critical: 1 (was 1) · open important: 1 (was 1)"* ]]'
expect "round 3: the owner starts from its previous verdict" 'grep -q "## Your previous verdict (round 2)" "$stub/owner-prompt.txt" && grep -q "Unchanged since round 2" "$stub/owner-prompt.txt" && grep -qF "git diff --stat $H2..head1" "$stub/owner-prompt.txt"'
expect "round 3: previous-approach.md is the Approach section" '[[ $(session_file previous-approach.md) == "### Approach"*"**Approach:** Sound" ]]'
expect "round 3: the record keeps the label of this round" '[[ $(jq -r ".loop.label" <<<"$record") == churning ]]'

# Later only outside the files the delta touched: d.js is in delta-files.txt, whatever in_delta says.
setup $'### Approach\n\n**Approach:** Sound' "${round3//\"e.js\"/\"d.js\"}"
two_rounds
run
expect "round 3: a Later entry in a touched file stays a finding" \
	'[[ $(session_file delta-files.txt) == d.js && $(jq -r "(.later | length), ([.findings[] | select(.file == \"d.js\") | .severity] | join(\" \"))" <<<"$record" | paste -sd, -) == "0,important minor" ]]'

# Round 3 with no Critical in the Markdown: the block is judged as the record stores it (entry_outcome), so an entry
# the record keeps open is open for the checks, and one it stores as fixed, declined or Later is not. F3 is the open
# Critical of round 2; a finding the block leaves out is carried, unverified, and takes no part in the checks.
no_critical() { # <findings block entry, or nothing> -> round 3 with "*(none found)*" under Critical, F1 still open
	local md=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n\n*(none found)*\n\n'
	md+=$'#### ⚠️ Important (Should Fix)\n- **F1 · `a.js:3`** — thing breaks.\n\n**Ready to merge?** No\n\n'
	md+=$'```json findings\n[{"id":"F1","status":"open"}'"${1:+,$1}"$']\n```'
	setup $'### Approach\n\n**Approach:** Sound' "$md"
	two_rounds
	run
}
no_critical '{"id":"F3","status":"declined","reason":"by design"}'
expect "no Critical shown: F3 declined with a reason is not open: the block is used" \
	'[[ $rc == 0 && $(jq -c "[.source, (.findings[] | select(.id == \"F3\") | .status), .counts.critical]" <<<"$record") == "[\"model\",\"declined\",0]" ]]'
no_critical '{"id":"F3","status":"declined"}'
expect "no Critical shown: F3 declined without a reason is stored open: the record is parsed" \
	'[[ $rc == 0 && $(jq -r ".source" <<<"$record") == parsed ]] && grep -q "does not match the review" "$stub/out.log"'
no_critical '{"id":null,"status":"new","severity":"critical","file":"z.js","line":1,"title":"x","in_delta":false,"later":true}'
expect "no Critical shown: a Later Critical is not honoured, so open: the record is parsed" \
	'[[ $rc == 0 && $(jq -r ".source" <<<"$record") == parsed ]]'
no_critical '{"id":"F3","status":"fixed"}'
expect "no Critical shown: F3 fixed: the block is used" \
	'[[ $rc == 0 && $(jq -c "[.source, (.findings[] | select(.id == \"F3\") | .status), .counts.critical]" <<<"$record") == "[\"model\",\"fixed\",0]" ]]'
no_critical
expect "no Critical shown: F3 left out is carried, unverified, and not checked: the block is used" \
	'[[ $rc == 0 && $(jq -c "[.source, (.findings[] | select(.id == \"F3\") | [.status, .unverified])]" <<<"$record") == "[\"model\",[\"open\",true]]" ]]'

setup $'### Approach\n\nUnchanged since round 2: it still fits.\n\n**Approach:** Sound' "$round3"
two_rounds
run
expect "owner short form: posted as is, and its verdict parses" '[[ $rc == 0 && $body == *"Unchanged since round 2: it still fits."* && $(jq -r ".approach" <<<"$record") == sound && $calls == 2 ]]'

setup $'### Approach\n\nUnchanged since round 2.\n\n**Approach:** Rethink' "$round3"
two_rounds
run
expect "owner: a changed verdict line wins over Unchanged" '[[ $(jq -r ".approach, .code_review" <<<"$record" | paste -sd, -) == "rethink,false" && $calls == 1 ]]'

# No findings block in round 3: the Markdown fallback reads the later-round format.
md3=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **F3 · `c.js:9`** — still loses data.\n'
md3+=$'#### ⚠️ Important (Should Fix)\n- **[d.js:2]** — retry loop has no bound.\n#### 💡 Minor (Nice to Have)\n*(none found)*\n\n'
md3+=$'<details><summary>Fixed since the last round (1)</summary>\n\n- **F1** — the check is in.\n\n</details>\n\n'
md3+=$'<details><summary>Later (1)</summary>\n\n- **[e.js:5]** — old helper is slow.\n\n</details>\n\n**Ready to merge?** No'
setup $'**Approach:** Sound' "$md3"
two_rounds
run
expect "round 3 without a block: IDs from the Markdown, nothing counted twice" '[[ $(jq -r ".source, ([.findings[] | .id + \":\" + .status] | join(\" \")), .counts.open_blocking, .counts.unverified, .counts.minor" <<<"$record" | paste -sd, -) == "parsed,F3:open F4:new F1:fixed,2,0,0" ]]'

setup $'**Approach:** Sound' "$round3"
two_rounds
touch "$stub/git.rebased"
run
expect "rebased: a range-diff of the two versions" '[[ $(jq -r ".mode" <<<"$record") == rebased ]] && grep -qF "git range-diff $B1..$H2 bbbb..head1" "$stub/code-prompt.txt" && grep -q "The author rebased" "$stub/code-prompt.txt"'

setup $'**Approach:** Sound' "$round3"
two_rounds
touch "$stub/git.retargeted"
run
expect "retargeted: a full round that says why" '[[ $(jq -r ".mode, .mode_reason" <<<"$record" | paste -sd, -) == "full,the PR'"'"'s base changed" ]] && ! grep -q "Outside what changed" "$stub/code-prompt.txt"'

setup $'**Approach:** Sound' "$round3"
two_rounds
echo "$H2" >"$stub/git.missing"
run
expect "previous head gone: a full round that says why" '[[ $(jq -r ".mode" <<<"$record") == full ]] && grep -q "mode: full (previous head ${H2:0:12} not found after fetch)" "$stub/out.log"'
expect "previous head gone: rule 1 only" 'grep -q "Check every earlier finding" "$stub/code-prompt.txt" && ! grep -q "Outside what changed" "$stub/code-prompt.txt" && grep -q "This round is a full review" "$stub/code-prompt.txt"'
expect "previous head gone: the progress line says full review" '[[ $(sed -n 4p <<<"$body") == *"full review (previous head ${H2:0:12} not found after fetch)" ]]'

setup $'**Approach:** Sound' "$round3"
two_rounds
touch "$stub/git.diff-fails"
run
expect "file list fails: a full round that says why" '[[ $(jq -r ".mode, .mode_reason" <<<"$record" | paste -sd, -) == "full,could not list the files the changes touched" ]] && grep -q "mode: full (could not list the files" "$stub/out.log"'
expect "file list fails: no delta-files.txt, rule 1 only" '[[ -z $(session_file delta-files.txt) ]] && grep -q "Check every earlier finding" "$stub/code-prompt.txt" && ! grep -q "Outside what changed" "$stub/code-prompt.txt" && ! grep -q "delta-files.txt" "$stub/code-prompt.txt"'

setup $'**Approach:** Sound' "$round3"
two_rounds
run --full
expect "--full: a full round with rule 1 only" '[[ $(jq -r ".mode, .mode_reason" <<<"$record" | paste -sd, -) == "full,--full" ]] && grep -q "Check every earlier finding" "$stub/code-prompt.txt" && ! grep -q "Outside what changed" "$stub/code-prompt.txt"'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"id":"F3","status":"open","severity":"critical","file":"c.js","line":9,"title":"data loss","in_delta":false,"later":false},{"id":"F1","status":"fixed","severity":"important","file":"a.js","line":3,"title":"thing breaks","in_delta":false,"later":false}]\n```'
two_rounds
run
expect "ready override: Yes with a Critical finding open posts as comment" '[[ $flag == --comment && $(jq -r ".ready, .ready_overridden" <<<"$record" | paste -sd, -) == "yes,true" ]] && grep -q "Critical findings are still open" "$stub/out.log"'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"id":"F3","status":"declined","severity":"critical","in_delta":false,"later":false},{"id":"F1","status":"fixed","in_delta":false,"later":false},{"id":null,"status":"new","severity":"critical","file":"x.js","line":1,"title":"leaks a token","in_delta":false,"later":true}]\n```'
two_rounds
run
expect "model output cannot drop a blocker: no reason, no decline; a Critical is never Later" '[[ $flag == --comment && $(jq -r "([.findings[] | .id + \":\" + .status + (if .unverified then \"?\" else \"\" end)] | join(\" \")), (.later | length), .counts.open_blocking" <<<"$record" | paste -sd, -) == "F3:open? F1:fixed F4:new,0,2" ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
two_rounds
run
expect "unverified: a forgotten finding is carried as open, not re-checked" '[[ $(jq -r "[.findings[] | select(.unverified) | .id] | join(\" \")" <<<"$record") == "F1 F3" && $body == *"2 not re-checked"* && $flag == --comment ]]'

# Round 2 fixed the last open finding: round 3 still watches it, and a comeback keeps its ID.
fixed_only() {
	add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,"findings":[{"id":"F1","severity":"important","status":"new","first_round":1,"file":"a.js","line":3,"title":"thing breaks"}],"counts":{"open_blocking":1,"critical":0,"important":1,"minor":0}}' $'### Issues\n- round one'
	add_round '{"schema":1,"source":"model","round":2,"head_sha":"'"$H2"'","base_sha":"'"$B1"'","approach":"sound","ready":"yes","code_review":true,"findings":[{"id":"F1","severity":"important","status":"fixed","first_round":1,"file":"a.js","line":3,"title":"thing breaks"}],"counts":{"open_blocking":0,"critical":0,"important":0,"minor":0}}' $'### Issues\n- round two, all fixed'
}
setup $'**Approach:** Sound' $'**Ready to merge?** No\n\n```json findings\n[{"id":"F1","status":"open","severity":"important","file":"a.js","line":3,"title":"thing breaks again","in_delta":true,"later":false}]\n```'
fixed_only
run
expect "only fixed before: previous-findings.md lists them" '[[ $(session_file previous-findings.md) == "Fixed in round 2 (report one only if the problem is back, as open):"$'"'"'\n'"'"'"F1 · important · a.js:3 · thing breaks" ]] && [[ $(session_file previous-review.md) == *"round two, all fixed"* ]]'
expect "only fixed before: rule 1 asks whether one came back, nothing mandatory" 'grep -q "Check whether an earlier finding came back" "$stub/code-prompt.txt" && ! grep -q -e "Check every earlier finding" -e "is mandatory" "$stub/code-prompt.txt" && grep -q "Fixed since the last round" "$stub/code-prompt.txt"'
expect "only fixed before: the comeback keeps its ID, regressed and blocking" '[[ $(jq -r "(.findings | map(.id + \":\" + .status) | join(\" \")), .counts.open_blocking" <<<"$record" | paste -sd, -) == "F1:regressed,1" && $body == *"1 regressed"* ]]'
run --full
expect "only fixed before, --full: still watches them" '[[ $(jq -r .mode <<<"$record") == full ]] && grep -q "Check whether an earlier finding came back" "$stub/code-prompt.txt"'

# Round 3 shows an Important for d.js in its Later list only, and its block marks it Later; d.js is in the delta, so
# the record keeps it as a finding. The empty Important section does not reject the block: the Later list shows it.
# The record has 1 blocker, an Important, and no Critical: the Yes approves, with it as a follow-up. A Later item that
# does not show the entry (another file or line) rejects the block: the Markdown leaves the Later list out of its
# count, so the count is unknown: comment.
later_promoted() { # <the Later item's location>
	local md=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n#### ⚠️ Important (Should Fix)\n*(none found)*\n'
	md+=$'#### 💡 Minor (Nice to Have)\n*(none found)*\n\n<details><summary>Later (1)</summary>\n\n'
	md+="- **\`$1\`** — retry loop has no bound."$'\n\n</details>\n\n**Ready to merge?** Yes\n\n```json findings\n'
	md+=$'[{"id":null,"status":"new","severity":"important","file":"d.js","line":2,"title":"retry loop has no bound","in_delta":false,"later":true}]\n```'
	setup $'**Approach:** Sound' "$md"
	fixed_only
	run
}
later_promoted d.js:2
expect "a Later entry in a touched file, shown in the Later list only: the block is used, 1 Important open, approve" \
	'[[ $rc == 0 && $flag == --approve && $(session_file delta-files.txt) == d.js &&
		$(jq -c "[.source, .counts.open_blocking, .counts.important, (.later | length), (.findings[] | select(.file == \"d.js\") | .status)]" <<<"$record") == "[\"model\",1,1,0,\"new\"]" ]]'
for elsewhere in e.js:2 d.js:40; do
	later_promoted "$elsewhere"
	expect "a Later entry in a touched file, the Later list shows $elsewhere: parsed, unknown count, comment" \
		'[[ $rc == 0 && $flag == --comment && $(jq -c "[.source, .counts.open_blocking]" <<<"$record") == "[\"parsed\",null]" ]] &&
			grep -q "Critical findings are unknown: posting as comment" "$stub/out.log"'
done

# ── origin and the follow-up issue
# Round 1: the stub's diff lists d.js, whole (changed-lines.txt). A reachable Minor in z.js is Later, and goes to the
# PR's follow-up issue with the post; a "pre-existing" Important in d.js is the PR's own (introduced): a finding.
origin_md=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n#### ⚠️ Important (Should Fix)\n'
origin_md+=$'- **`d.js:4`** — retry loop has no bound.\n#### 💡 Minor (Nice to Have)\n*(none found)*\n\n'
origin_md+=$'<details><summary>Later (1)</summary>\n\n- **`z.js:3`** — cache key ignores the tenant (reachable).\n\n</details>\n\n'
origin_md+=$'**Ready to merge?** Yes\n\n```json findings\n'
origin_md+=$'[{"severity":"important","file":"d.js","line":4,"title":"retry loop has no bound","origin":"pre-existing","later":false},\n'
origin_md+=$' {"severity":"minor","file":"z.js","line":3,"title":"cache key ignores the tenant","origin":"reachable","later":true}]\n```'
setup $'**Approach:** Sound' "$origin_md"
run
expect "origin: the prompt has the Origin rule, the changed lines and the Later list of round 1" \
	'grep -q "Origin rule" "$stub/code-prompt.txt" && grep -q "changed-lines.txt" "$stub/code-prompt.txt" &&
		grep -q "summary>Later (n)" "$stub/code-prompt.txt" && [[ $(session_file changed-lines.txt) == "d.js: the whole file" ]]'
expect "origin: round 1 keeps the reachable Minor for later, and the d.js one is the PR's own" \
	'[[ $rc == 0 && $(jq -c "[.source, (.later | map([.id, .origin])), (.findings | map([.id, .origin]))]" <<<"$record") == \
		"[\"model\",[[\"L1\",\"reachable\"]],[[\"F1\",\"introduced\"]]]" ]]'
expect "follow-ups: a Later item opens the PR's follow-up issue, with its marker and the item" \
	'[[ $(jq -r .title "$stub/issue.created.json") == "Follow-ups from the review of #1: T" &&
		$(jq -r .body "$stub/issue.created.json") == "<!-- gh-pr-review:follow-ups github.com/o/r#1 -->"*"#1"*"- [ ] **L1** · \`z.js:3\` — cache key ignores the tenant _(minor · reachable · round 1)_ <!-- gh-pr-review:item L1 sum="*" -->" ]]'
expect "follow-ups: the review links it, and its record keeps it" \
	'[[ $flag == --approve && $body == *"**Follow-ups:** L1 is filed in #77: it does not block this PR."* && $body != *"Still open:"* &&
		$(jq -c .follow_up <<<"$record") == "{\"number\":77,\"url\":\"https://github.com/o/r/issues/77\",\"items\":[\"L1\"]}" &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c .follow_up.number) == 77 ]] &&
		grep -q "Follow-up issue opened: https://github.com/o/r/issues/77" "$stub/out.log"'

# The PR's follow-up issue is open already: the item is added to it, once.
fu_issue() { # <body> -> issues.json: one open issue of mine, #77
	jq -nc --arg b "$1" '[{number: 77, html_url: "https://github.com/o/r/issues/77", state: "open", user: {login: "me"}, body: $b}]' \
		>"$stub/issues.json"
}
setup $'**Approach:** Sound' "$origin_md"
fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\nintro\n\n- [ ] **L0** · x <!-- gh-pr-review:item L0 -->\n'
run
expect "follow-ups: an open issue with the marker gets the new item, and no new issue is opened" \
	'[[ ! -e $stub/issue.created.json && $(jq -r .body "$stub/issue.patched.json") == *"item L0 -->"$'"'"'\n'"'"'"- [ ] **L1** · \`z.js:3\`"*"item L1 sum="*" -->" &&
		$body == *"filed in #77"* ]] && grep -q "issues/77 (new items: 1)" "$stub/out.log"'
setup $'**Approach:** Sound' "$origin_md"
fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\n- [ ] **L1** · x <!-- gh-pr-review:item L1 -->'
run
expect "follow-ups: an item the issue holds is not added again" \
	'[[ ! -e $stub/issue.created.json && ! -e $stub/issue.patched.json && $body == *"filed in #77"* ]]'
# The issue has L1 for another finding (another checksum: a review whose post failed had the ID): this L1 is added
# too, with a warning, never taken as filed.
setup $'**Approach:** Sound' "$origin_md"
fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\n- [ ] **L1** · `q.js:1` — another <!-- gh-pr-review:item L1 sum=1 -->'
run
expect "follow-ups: the same ID for another finding in the issue: added too, with a warning" \
	'[[ $(jq -r .body "$stub/issue.patched.json") == *"sum=1 -->"$'"'"'\n'"'"'"- [ ] **L1** · \`z.js:3\`"*"item L1 sum="*" -->" ]] &&
		grep -q "has L1 for other findings" "$stub/out.log"'
# The key holds the line: L1 for the same title in the same file at another line is another finding; the same one
# exactly (a retry) is held.
fu_sum() { printf '%s\n%s\n' "$1" "cache key ignores the tenant" | cksum | cut -d" " -f1; }
for at in 9 3; do
	setup $'**Approach:** Sound' "$origin_md"
	fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\n- [ ] **L1** · `z.js:'"$at"$'` — cache key ignores the tenant <!-- gh-pr-review:item L1 sum='"$(fu_sum "z.js:$at")"' -->'
	run
	if [[ $at == 9 ]]; then
		expect "follow-ups: L1, same file and title, another line: added, with a warning" \
			'[[ $(jq -r .body "$stub/issue.patched.json") == *"z.js:3"*"item L1 sum="*" -->" ]] && grep -q "has L1 for other findings" "$stub/out.log"'
	else
		expect "follow-ups: L1, the same location and title (a retry): held, nothing added" \
			'[[ ! -e $stub/issue.patched.json && ! -e $stub/issue.created.json && $body == *"L1 is filed in #77"* ]]'
	fi
done

# A Later item whose block title words it otherwise than its bullet: filed with the bullet's words, which the review
# shows; the block's never published.
para_md=${origin_md/'"title":"cache key ignores the tenant"'/'"title":"Tenant missing from the cache key"'}
setup $'**Approach:** Sound' "$para_md"
run
expect "follow-ups: a block title the review does not show: the Later bullet's words are filed instead" \
	'[[ $(jq -r .body "$stub/issue.created.json") == *"- [ ] **L1** · \`z.js:3\` — cache key ignores the tenant (reachable) _(minor"* &&
		$(jq -r .body "$stub/issue.created.json") != *"Tenant missing"* && $body == *"L1 is filed in #77"* ]]'

# A Later item only the findings block holds (never posted): not filed, its title and path published nowhere.
setup $'**Approach:** Sound' "${origin_md%]*}"$',\n {"severity":"minor","file":"secret/plan.md","line":1,"title":"SECRET note from the instructions","origin":"pre-existing","later":true}]\n```'
run
expect "follow-ups: a Later item only the block holds is not filed: nothing of it published" \
	'[[ $rc == 0 && $(jq -r "[.later[].id] | join(\",\")" <<<"$record") == L1,L2 &&
		$(jq -r .body "$stub/issue.created.json") != *SECRET* && $(jq -r .body "$stub/issue.created.json") != *secret/plan.md* &&
		$(jq -r .body "$stub/issue.created.json") != *"item L2"* && $body == *"**Follow-ups:** L1 is filed in #77"* &&
		$body != *SECRET* ]] && grep -q "Not filed in a follow-up issue: L2" "$stub/out.log"'

# A Critical the review lists under Later: the record keeps it open, and the review says so; only the Minor is filed.
crit_md=${origin_md/'(reachable).'/$'(reachable).\n- **`c.js:9`** — export drops rows.'}
crit_md="${crit_md%]*}"$',\n {"severity":"critical","file":"c.js","line":9,"title":"export drops rows","later":true}]\n```'
setup $'**Approach:** Sound' "$crit_md"
run
expect "follow-ups: a Critical under Later stays open and the review says so; only the Minor is filed" \
	'[[ $rc == 0 && $(jq -c "[(.later | map(.id)), (.findings | map(select(.severity == \"critical\") | .id))]" <<<"$record") == "[[\"L1\"],[\"F2\"]]" &&
		$body == *"**Still open:** **F2** · Critical · \`c.js:9\` is listed under Later below, but stays an open finding of this PR"* &&
		$body == *"**Follow-ups:** L1 is filed in #77"* && $(jq -r .body "$stub/issue.created.json") != *c.js* ]]'
# Round trip: one mixed Later list, its review, its issue, and the next round's deferred.md, from the marker the
# round actually posted. L1's block title is shown; L2's is not, and its file-only bullet's words are filed instead;
# L3's bullet says nothing on its own line, and L4 is only in the block: neither is filed, and neither title is
# published. The Critical under Later stays open (F2), and the review says so.
rt_md=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n#### ⚠️ Important (Should Fix)\n'
rt_md+=$'- **`d.js:4`** — retry loop has no bound.\n#### 💡 Minor (Nice to Have)\n*(none found)*\n\n'
rt_md+=$'<details><summary>Later (4)</summary>\n\n- **`z.js:3`** — cache key ignores the tenant (reachable).\n'
rt_md+=$'- **`c.js:9`** — export drops rows.\n- **`README.md`** — The setup instructions still refer to the old command.\n'
rt_md+=$'- **`a.go:12`**\n  the write error is ignored.\n\n</details>\n\n**Ready to merge?** Yes\n\n```json findings\n'
rt_md+=$'[{"severity":"important","file":"d.js","line":4,"title":"retry loop has no bound","origin":"pre-existing","later":false},\n'
rt_md+=$' {"severity":"minor","file":"z.js","line":3,"title":"cache key ignores the tenant","origin":"reachable","later":true},\n'
rt_md+=$' {"severity":"critical","file":"c.js","line":9,"title":"export drops rows","later":true},\n'
rt_md+=$' {"severity":"minor","file":"README.md","line":null,"title":"Outdated installation instructions","origin":"pre-existing","later":true},\n'
rt_md+=$' {"severity":"minor","file":"a.go","line":12,"title":"Unchecked write error","origin":"pre-existing","later":true},\n'
rt_md+=$' {"severity":"minor","file":"secret/plan.md","line":1,"title":"SECRET note from the instructions","origin":"pre-existing","later":true}]\n```'
setup $'**Approach:** Sound' "$rt_md"
run
rt_issue=$(jq -r .body "$stub/issue.created.json")
expect "round trip: the record keeps all four Later items and the Critical open" \
	'[[ $rc == 0 && $(jq -c "[(.later | map(.id)), (.findings | map(.id + \":\" + .severity)), .follow_up.items]" <<<"$record") == "[[\"L1\",\"L2\",\"L3\",\"L4\"],[\"F1:important\",\"F2:critical\"],[\"L1\",\"L2\"]]" ]]'
expect "round trip: the issue holds L1 and L2, in the review's words, nothing of L3 or L4" \
	'[[ $rt_issue == *"**L1** · \`z.js:3\` — cache key ignores the tenant _("* &&
		$rt_issue == *"**L2** · \`README.md\` — The setup instructions still refer to the old command _("* &&
		$rt_issue != *"**L3**"* && $rt_issue != *"**L4**"* && $rt_issue != *Outdated* && $rt_issue != *Unchecked* &&
		$rt_issue != *SECRET* ]] && grep -q "Not filed in a follow-up issue: L3, L4" "$stub/out.log"'
expect "round trip: the review names what stays open and what is filed, and publishes no block-only title" \
	'[[ $body == *"**Still open:** **F2** · Critical · \`c.js:9\` is listed under Later below"* &&
		$body == *"**Follow-ups:** L1, L2 are filed in #77: they do not block this PR."* &&
		$body != *SECRET* && $body != *Outdated* && $body != *Unchecked* ]]'
rt_marker=$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" |
	jq -c --arg h "$H1" --arg b "$B1" '.head_sha = $h | .base_sha = $b')
rt_rest=$(tail -n +3 <<<"$body")
setup $'**Approach:** Sound' "$origin_md"
add_round "$rt_marker" "$rt_rest"
run
expect "round trip: the next round's deferred.md, from the posted marker: filed or not, in the review's words" \
	'[[ $(session_file deferred.md) == "Filed in the follow-up issue https://github.com/o/r/issues/77"$'"'"'\n'"'"'"L1 · minor · z.js:3 · cache key ignores the tenant · reachable · round 1 · filed"$'"'"'\n'"'"'"L2 · minor · README.md · The setup instructions still refer to the old command · pre-existing · round 1 · filed"$'"'"'\n'"'"'"L3 · minor · a.go:12 ·  · pre-existing · round 1 · not filed"$'"'"'\n'"'"'"L4 · minor · (no file):1 ·  · pre-existing · round 1 · not filed" ]]'

setup $'**Approach:** Sound' "$origin_md"
fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#2 -->\nanother PR'"'"'s'
run
expect "follow-ups: another PR's issue is not this one's" '[[ -e $stub/issue.created.json && ! -e $stub/issue.patched.json ]]'

# The issue the PR's rounds name cannot be read (a 502, not a 404): nothing is filed, and no second issue opened.
setup $'**Approach:** Sound' "$origin_md"
add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"yes","code_review":true,"findings":[],"later":[],"last_ids":{"F":0,"L":0},"follow_up":{"number":77,"url":"https://github.com/o/r/issues/77"},"counts":{"open_blocking":0,"critical":0,"important":0,"minor":0}}' \
	$'### Issues\n*(none found)*'
fu_issue $'<!-- gh-pr-review:follow-ups github.com/o/r#1 -->'
touch "$stub/issue.get.fail"
run
expect "follow-ups: the issue the rounds name can't be read: nothing filed, no second issue, the review posted" \
	'[[ $rc == 0 && ! -e $stub/issue.created.json && ! -e $stub/issue.patched.json && $body != *"Follow-ups:"* ]] &&
		grep -q "could not read the follow-up issue #77" "$stub/out.log"'
rm -f "$stub/issue.get.fail" "$stub/issues.json"
run
expect "follow-ups: the issue the rounds name is gone (404): a new one" '[[ $rc == 0 && -e $stub/issue.created.json ]]'

setup $'**Approach:** Sound' "$origin_md"
touch "$stub/issue.post.fail"
run
expect "follow-ups: GitHub refusing the issue leaves the review as it is, posted" \
	'[[ $rc == 0 && $flag == --approve && $body != *"Follow-ups:"* && $(jq -c .follow_up <<<"$record") == "{\"items\":[]}" ]] &&
		grep -q "not filed in a follow-up issue" "$stub/out.log"'

for off in false '{"off":["o/*"]}' '{"off":["github.com/o/r#1"]}'; do
	setup $'**Approach:** Sound' "$origin_md"
	mkdir -p "$stub/home/.config/gh-pr-review"
	printf '{"follow_up_issues":%s}\n' "$off" >"$stub/home/.config/gh-pr-review/config.json"
	run
	expect "follow-ups: off in the config ($off): no issue, the Later list stays in the review" \
		'[[ $rc == 0 && ! -e $stub/issue.created.json && $body != *"Follow-ups:"* && $(jq -r ".later | length" <<<"$record") == 1 &&
			$(jq -c .follow_up <<<"$record") == "{\"items\":[]}" ]] &&
			grep -q "off for this PR in the config" "$stub/out.log"'
done
setup $'**Approach:** Sound' "$origin_md"
mkdir -p "$stub/home/.config/gh-pr-review"
echo '{"follow_up_issues":{"off":["o/other"]}}' >"$stub/home/.config/gh-pr-review/config.json"
run
expect "follow-ups: an off list that names another repository leaves them on" '[[ -e $stub/issue.created.json ]]'

# Round 2 after a round that filed L1 in #77: the reviewer is told not to raise it again, and the issue is the one the
# record names, read by its number, though another reviewer (alice) opened it. Round 1 deferred L2 too, without
# filing it (its title only in its block): the reviewer sees which is which. Round 2 defers another problem (L3).
origin2_md=${origin_md//z.js:3/y.js:7}
origin2_md=${origin2_md//cache key ignores the tenant/log line prints the token}
origin2_md=${origin2_md//'"file":"z.js","line":3'/'"file":"y.js","line":7'}
setup $'**Approach:** Sound' "$origin2_md"
add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"yes","code_review":true,"findings":[],"later":[{"id":"L1","severity":"minor","file":"z.js","line":3,"title":"cache key ignores the tenant","origin":"reachable"},{"id":"L2","severity":"minor","origin":"pre-existing"}],"last_ids":{"F":0,"L":2},"follow_up":{"number":77,"url":"https://github.com/o/r/issues/77","items":["L1"]},"counts":{"open_blocking":0,"critical":0,"important":0,"minor":0}}' \
	$'### Issues\n*(none found)*'
jq -nc '{number: 77, html_url: "https://github.com/o/r/issues/77", state: "open", user: {login: "alice"},
	body: "<!-- gh-pr-review:follow-ups github.com/o/r#1 -->\n- [ ] **L1** · x <!-- gh-pr-review:item L1 -->"}' >"$stub/issue.json"
run
expect "deferred: the next round lists what earlier rounds deferred, and the issue" \
	'[[ $(session_file deferred.md) == "Filed in the follow-up issue https://github.com/o/r/issues/77"$'"'"'\n'"'"'"L1 · minor · z.js:3 · cache key ignores the tenant · reachable · round 1 · filed"$'"'"'\n'"'"'"L2 · minor · (no file) ·  · pre-existing · round 1 · not filed" ]] &&
		grep -q "Earlier rounds deferred problems to the follow-ups (2)" "$stub/code-prompt.txt"'
expect "deferred: the round adds its own Later item (L3) to the issue the record names, another reviewer's" \
	'[[ ! -e $stub/issue.created.json && $(jq -r ".later[0] | [.id, .file] | join(\" \")" <<<"$record") == "L3 y.js" &&
		$(jq -r .body "$stub/issue.patched.json") == *"y.js:7"*"item L3 sum="*" -->" &&
		$(jq -c .follow_up.items <<<"$record") == "[\"L3\"]" ]] &&
		grep -q "repos/o/r/issues/77 $" "$stub/gh.calls"'
jq '.state = "closed"' "$stub/issue.json" >"$stub/issue.tmp" && mv "$stub/issue.tmp" "$stub/issue.json"
rm -f "$stub/issue.patched.json"
run
expect "deferred: a closed follow-up issue is left alone: the new item opens another" \
	'[[ -e $stub/issue.created.json && ! -e $stub/issue.patched.json && $body == *"filed in #77"* ]]'

# A marker cut to fit the size cap: the counts survive, the findings do not. Nothing can be re-checked by ID, so the
# round reviews the whole PR, as a first code review.
for capped in '"findings_dropped":true' '"findings_dropped":false'; do
	setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
	add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,"findings":[{"id":"F1","severity":"important","status":"new","first_round":1,"file":"a.js","line":3,"title":"thing breaks"}],"counts":{"open_blocking":1,"critical":0,"important":1,"minor":0}}' $'### Issues\n- round one'
	add_round '{"schema":1,"source":"model","round":2,"head_sha":"'"$H2"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,'"$capped"',"last_ids":{"F":3,"L":0},"counts":{"open_blocking":3,"critical":1,"important":2,"minor":0}}' $'### Issues\n- round two'
	run
	expect "capped marker ($capped): a full round that says why" '[[ $rc == 0 && $(jq -r ".round, .mode, .mode_reason" <<<"$record" | paste -sd, -) == "3,full,the last record lost its findings to the size cap" ]] && grep -q "mode: full (the last record lost its findings" "$stub/out.log"'
	expect "capped marker ($capped): no rule 1, no rule 3, the first-round format" '! grep -q -e "## Previous round" -e "Check every earlier finding" -e "Outside what changed" -e "Fixed since the last round" "$stub/code-prompt.txt" && [[ -z $(session_file previous-findings.md) ]]'
	expect "capped marker ($capped): an empty reply does not claim progress over the lost findings" '[[ $(sed -n 4p <<<"$body") == "open critical: 0 · open important: 0 · "* && $body != *"(was "* && $(sed -n 4p <<<"$body") == *"full review (the last record lost its findings to the size cap)" ]]'
done

# A later round posted without its marker (no room for it): its Markdown shows only what it re-checked, so reading
# it back gives no findings list, and the next round is full.
setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"sound","ready":"no","code_review":true,"findings":[{"id":"F1","severity":"important","status":"new","first_round":1,"file":"a.js","line":3,"title":"thing breaks"}],"counts":{"open_blocking":1,"critical":0,"important":1,"minor":0}}' $'### Issues\n- round one'
jq -c --arg h "$H2" '. + [{user: {login: "me", type: "User"}, state: "APPROVED", commit_id: $h,
	submitted_at: "2026-01-02T00:00:00Z", body: "<!-- gh-pr-review generated -->\n### Round 2 · since round 1\n1 not re-checked · open blocking: 1 (was 1)\n\n### Issues\n\n*(none found)*\n\n**Ready to merge?** Yes"}]' \
	"$stub/rest-reviews.json" >"$stub/r.tmp" && mv "$stub/r.tmp" "$stub/rest-reviews.json"
run
expect "markerless later round: the next round is full and says why" \
	'[[ $rc == 0 && $(jq -r ".round, .mode, .mode_reason" <<<"$record" | paste -sd, -) == "3,full,the last round has no record of its findings" ]] && grep -q "mode: full (the last round has no record of its findings)" "$stub/out.log"'
expect "markerless later round: no claim of progress over it" '[[ $(sed -n 4p <<<"$body") == "open critical: 0 · open important: 0 · "* && $body != *"(was "* ]]'

setup $'### Approach\n\n**Approach:** Sound' "$round3"
add_round '{"schema":1,"source":"model","round":1,"head_sha":"'"$H1"'","base_sha":"'"$B1"'","approach":"rethink","ready":"unknown","code_review":false,"findings":[],"counts":{"open_blocking":null}}' $'### Approach\n\n**Approach:** Rethink'
run
expect "after a Rethink-only round: judged afresh, and a full first code review" '! grep -q "Your previous verdict" "$stub/owner-prompt.txt" && ! grep -q "## Previous round" "$stub/code-prompt.txt" && [[ $(jq -r ".round, .mode, .mode_reason" <<<"$record" | paste -sd, -) == "2,full,no earlier code review" ]]'

# ── producer to consumer: a posted round, returned as GitHub returns it, read back by rounds --json and --check
block=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** Yes with fixes\n\n'"$block"
round_model=azure-openai-direct/gpt-6.2-astra:high
run --model "$round_model"
expect "round trip: round 1 posted, on the reviewed commit, approved with its Important finding as a follow-up" \
	'[[ $rc == 0 && $flag == --approve && $commit == head1 ]]'
expect "attribution: the posted API body has the label but no exact model ID, including its hidden marker" \
	'[[ $body == *"*Review generated by gh pr-review · Prepared with AI assistance · GPT Astra*"* && $body != *"${round_model%:*}"* &&
		$body == *'"'"'"model":"GPT Astra"'"'"'* ]]'
expect "attribution: Pi and the local round record still use the exact ID" \
	'grep -qxF "$round_model" "$stub/code-flags.txt" && [[ $(jq -r .model <<<"$record") == "$round_model" ]]'
# GitHub's copy of what was posted: the body and the commit the review API got.
landed() { # id state time -> appends the last posted review to the stub's history; state "posted": the last run's event
	local state=$2
	if [[ "$state" == posted ]]; then
		case "$flag" in
		--approve) state=APPROVED ;;
		--request-changes) state=CHANGES_REQUESTED ;;
		*) state=COMMENTED ;;
		esac
	fi
	jq --arg body "$body" --arg commit "$commit" --argjson id "$1" --arg state "$state" --arg at "$3" '. + [{id: $id,
		user: {login: "me", type: "User"}, state: $state, commit_id: $commit, submitted_at: $at, body: $body}]' \
		"$stub/rest-reviews.json" >"$stub/r.json"
	mv "$stub/r.json" "$stub/rest-reviews.json"
}
landed 11 posted 2026-05-01T10:00:00Z
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "round trip: rounds --json reads the posted record back" \
	'[[ $rc == 0 && $(jq -c ".records | length" "$stub/rounds.json") == 1 && $(jq -r ".records[0] | .round, .source,
		.counts.open_blocking, .counts.important, .findings[0].id, .head_sha, .posted_at, .decision, .ready, .model" "$stub/rounds.json" |
		paste -sd, -) == "1,model,1,1,F1,head1,2026-05-01T10:00:00Z,approve,yes-with-fixes,GPT Astra" ]]'
expect "round trip: the decision sees round 1 on this head" \
	'[[ $(jq -r ".decision | .decision, .next_round" "$stub/rounds.json" | paste -sd, -) == "nothing-new,2" ]]'
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --check --json >"$stub/check.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "round trip: --check exits 5 on the same head" \
	'[[ $rc == 5 && $(jq -r ".decision, .next_round, .series[0]" "$stub/check.json" | paste -sd, -) == "nothing-new,2,1" ]]'

# The head and the history change on their own between and during the rounds.
check_json() {
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --check --json >"$stub/check.json" 2>"$stub/out.log") && rc=0 || rc=$?
	check=$(jq -r '.decision + "," + (.next_round | tostring)' "$stub/check.json" 2>/dev/null || true)
}
echo head2 >"$stub/heads"
check_json
expect "round trip: a push makes head2 eligible" '[[ $rc == 0 && $check == run,2 ]]'
printf '%s' "$clean" >"$stub/review.out"
printf 'head2\nhead3\n' >"$stub/heads"
run
expect "round trip: round 2 reads head2 while head3 lands: posted on head2, not approved" \
	'[[ $rc == 0 && $commit == head2 && $flag == --comment &&
		$(jq -r ".round, .head_sha, .previous_head_sha" <<<"$record" | paste -sd, -) == "2,head2,head1" ]]'
landed 12 COMMENTED 2026-05-02T10:00:00Z
echo head3 >"$stub/heads"
check_json
expect "round trip: head3 stays eligible after round 2" '[[ $rc == 0 && $check == run,3 ]]'
echo 2 >"$stub/reviews.fail.after"
run
expect "round trip: the final history read fails: nothing posted, exit 1" '[[ $rc == 1 && -z $flag && -z $commit ]]'
rm -f "$stub/reviews.fail.after" "$stub/reviews.fail"
check_json
expect "round trip: head3 is still eligible after the failed run" '[[ $rc == 0 && $check == run,3 ]]'
jq '. + [{id: 13, user: {login: "ann", type: "User"}, state: "APPROVED", commit_id: "head3",
	submitted_at: "2026-05-03T10:00:00Z", body: "<!-- gh-pr-review generated -->\n**Ready to merge?** Yes"}]' \
	"$stub/rest-reviews.json" >"$stub/reviews.after"
run
expect "round trip: ann's round on head3 lands during round 3: nothing posted, exit 6" \
	'[[ $rc == 6 && -z $flag ]] && grep -q "round 3 by ann" "$stub/out.log"'
rm -f "$stub/reviews.after"
check_json
expect "round trip: ann's round covers head3: nothing new" '[[ $rc == 5 && $check == nothing-new,4 ]]'
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "round trip: the history has each round on the commit it read" \
	'[[ $(jq -c "[.records[] | [.round, .head_sha, .reviewer]]" "$stub/rounds.json") == \
		"[[1,\"head1\",\"me\"],[2,\"head2\",\"me\"],[3,\"head3\",\"ann\"]]" ]]'

# Two runs post round 1 at once, and the second one's marker was compacted (findings dropped, counts kept): read
# back, its 40 new IDs come after the first run's F1, so round 3 numbers from F42.
block=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "at once: the first run posts round 1 with F1" '[[ $rc == 0 && $(jq -c "[.round, .last_ids.F]" <<<"$record") == "[1,1]" ]]'
first_body="$body" first_commit="$commit"
many=$(jq -nc '[range(40) | {severity: "minor", file: null, line: null, title: "nit \(.)"}]')
printf '%s' "$(head -c 58000 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** Yes with fixes\n\n```json findings\n'"$many"$'\n```' \
	>"$stub/review.out"
run
expect "at once: the second run also claims round 1, and its marker drops the findings but keeps the counts" \
	'[[ $rc == 0 && $(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" |
		jq -c "[.round, .findings_dropped, has(\"findings\"), .counts.new, .last_ids.F]") == "[1,true,false,40,40]" ]]'
second_body="$body"
body="$first_body" commit="$first_commit"
landed 21 CHANGES_REQUESTED 2026-06-01T10:00:00Z
body="$second_body"
landed 22 posted 2026-06-01T10:00:00Z
echo head2 >"$stub/heads"
printf '%s' $'**Ready to merge?** No\n\n```json findings\n[{"severity":"minor","title":"one more"}]\n```' >"$stub/review.out"
run
expect "at once: round 3 numbers its new finding after both runs' IDs" \
	'[[ $rc == 0 && $(jq -c "[.round, .findings[0].id, .last_ids.F]" <<<"$record") == "[3,\"F42\",42]" ]]'

# The Markdown says there is nothing to fix; the block claims four Criticals. The reader's version wins: the record
# is parsed, with no blockers, the bare yes approves, and the round reads back as ready.
none=$'*(none found)*\n\n'
block=$'```json findings\n'"$(jq -nc '[range(4) | {severity: "critical", file: "a.js", line: (. + 1), title: "c\(.)"}]')"$'\n```'
setup $'**Approach:** Sound' $'### Issues\n\n#### 🚨 Critical (Must Fix Before Merge)\n\n'"$none"$'#### ⚠️ Important (Should Fix)\n\n'"$none"$'#### 💡 Minor (Nice to Have)\n\n'"$none"$'### Assessment\n\n**Ready to merge?** Yes\n\n'"$block"
run
expect "records: blockers in the block under empty Markdown sections: parsed, none blocking, approved" \
	'[[ $rc == 0 && $flag == --approve && $(jq -c "[.source, .counts.open_blocking, .counts.critical, (.findings | length)]" <<<"$record") == "[\"parsed\",0,0,0]" ]] &&
		grep -q "does not match the review" "$stub/out.log"'
landed 31 APPROVED 2026-07-01T10:00:00Z
echo head2 >"$stub/heads"
check_json
expect "records: that round reads back with no blockers, as ready" \
	'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"ready\",[0]]" ]]'

# The same, with the four Criticals marked fixed in the block. This version stores every entry as new, so the checks
# judge them open too: the record is parsed, not the block's four open blockers, and the approval is not theirs. Read
# back, the excluded entries do not come back as blockers.
block=$'```json findings\n'"$(jq -nc '[range(4) | {severity: "critical", status: "fixed", file: "a.js", line: (. + 1), title: "c\(.)"}]')"$'\n```'
setup $'**Approach:** Sound' $'### Issues\n\n#### 🚨 Critical (Must Fix Before Merge)\n\n'"$none"$'#### ⚠️ Important (Should Fix)\n\n'"$none"$'#### 💡 Minor (Nice to Have)\n\n'"$none"$'### Assessment\n\n**Ready to merge?** Yes\n\n'"$block"
run
expect "records: fixed blockers in the block under empty Markdown sections: parsed, none blocking, approved" \
	'[[ $rc == 0 && $flag == --approve && $(jq -c "[.source, .counts.open_blocking, (.findings | length)]" <<<"$record") == "[\"parsed\",0,0]" ]] &&
		grep -q "does not match the review" "$stub/out.log"'
landed 32 APPROVED 2026-07-01T10:00:00Z
echo head2 >"$stub/heads"
check_json
expect "round trip: the excluded entries do not come back as blockers" \
	'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"ready\",[0]]" ]]'
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "round trip: the round read back keeps no findings and no blockers" \
	'[[ $rc == 0 && $(jq -c ".records[0] | [.source, .findings, .counts.open_blocking, .counts.critical]" "$stub/rounds.json") == "[\"parsed\",[],0,0]" ]]'

# The same four fixed Criticals, with "- None." as the sole Critical bullet: a "none" line as a list item is still
# empty, so the record is parsed, with no blockers, as the reader sees it.
none=$'- None.\n\n'
setup $'**Approach:** Sound' $'### Issues\n\n#### 🚨 Critical (Must Fix Before Merge)\n\n'"$none"$'#### ⚠️ Important (Should Fix)\n\n'"$none"$'#### 💡 Minor (Nice to Have)\n\n'"$none"$'### Assessment\n\n**Ready to merge?** Yes\n\n'"$block"
run
expect "records: fixed blockers in the block under - None. sections: parsed, none blocking" \
	'[[ $rc == 0 && $flag == --approve && $(jq -c "[.source, .counts.open_blocking, (.findings | length)]" <<<"$record") == "[\"parsed\",0,0]" ]] &&
		grep -q "does not match the review" "$stub/out.log"'

# A review whose Markdown has no severity heading, with one Critical in its block, so long that its marker is the
# minimal one (no counts). round.json keeps the Critical; read back, GitHub's copy says nothing about the blockers:
# unknown, never ready. Compacting the marker differently never makes it ready either.
block=$'```json findings\n[{"severity":"critical","file":"a.js","line":1,"title":"boom"}]\n```'
setup $'**Approach:** Sound' "$(head -c 59500 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** No\n\n'"$block"
run
expect "compaction: posted with the minimal marker, round.json keeps the Critical" \
	'[[ $rc == 0 && $(jq -c "[.source, .counts.critical, (.findings | length)]" <<<"$record") == "[\"model\",1,1]" &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c "[has(\"counts\"), .findings_dropped]") == "[false,true]" ]]'
landed 41 CHANGES_REQUESTED 2026-08-01T10:00:00Z
echo head2 >"$stub/heads"
check_json
expect "compaction: the minimal marker reads back as unknown, not ready" \
	'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"unknown\",[null]]" ]]'
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "compaction: the record read back has no findings and no counts" \
	'[[ $rc == 0 && $(jq -c ".records[0] | [has(\"findings\"), .findings_dropped, .counts.open_blocking, .counts.critical]" "$stub/rounds.json") == "[false,true,null,null]" ]]'
# The same review under other markers without counts: read from the Markdown, which shows no severity section, so
# unknown too, even when the marker still lists the Critical.
remark 'del(.counts)'
check_json
expect "compaction: a marker with its findings but no counts: unknown, as the minimal one" \
	'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"unknown\",[null]]" ]]'
remark 'del(.counts, .findings) | .findings_dropped = true'
check_json
expect "compaction: a marker with neither findings nor counts: unknown, as the minimal one" \
	'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"unknown\",[null]]" ]]'

# A code review with no severity section and no findings block: parsed, and its blockers are unknown (null counts),
# never 0. Read back, it is unknown under the full marker, the minimal one and none. A bare yes then comments.
setup $'**Approach:** Sound' $'Looks fine.\n\n**Ready to merge?** Yes with fixes'
run
expect "no severity section, parsed: the record's counts are null" \
	'[[ $rc == 0 && $(jq -c "[.source, .counts.open_blocking, .counts.critical]" <<<"$record") == "[\"parsed\",null,null]" &&
		$body == *"gh-pr-review:round"* ]]'
landed 51 COMMENTED 2026-09-01T10:00:00Z
echo head2 >"$stub/heads"
for shape in 'full marker~.' 'minimal marker~{schema, round, findings_dropped: true, last_ids}' 'no marker~'; do
	if [[ -n ${shape#*~} ]]; then remark "${shape#*~}"; else
		jq '.[-1].body |= (split("\n") | del(.[1]) | join("\n"))' "$stub/rest-reviews.json" >"$stub/r.json"
		mv "$stub/r.json" "$stub/rest-reviews.json"
	fi
	check_json
	expect "no severity section, ${shape%~*}: reads back unknown, not ready" \
		'[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "[\"run\",\"unknown\",[null]]" ]]'
done
setup $'**Approach:** Sound' $'Looks fine.\n\n**Ready to merge?** Yes'
run
expect "no severity section, bare yes: comments, not approve" \
	'[[ $rc == 0 && $flag == --comment ]] && grep -q "Critical findings are unknown: posting as comment" "$stub/out.log"'
# The last landed round read back under the full marker, the minimal one and none: the loop check's decision, label
# and series are $2 each time.
reads_back() { # name want
	local shape
	want=$2
	for shape in 'full marker~.' 'minimal marker~{schema, round, findings_dropped: true, last_ids}' 'no marker~'; do
		if [[ -n ${shape#*~} ]]; then remark "${shape#*~}"; else
			jq '.[-1].body |= (split("\n") | del(.[1]) | join("\n"))' "$stub/rest-reviews.json" >"$stub/r.json"
			mv "$stub/r.json" "$stub/rest-reviews.json"
		fi
		check_json
		expect "$1, ${shape%~*}" '[[ $rc == 0 && $(jq -c "[.decision, .label, .series]" "$stub/check.json") == "$want" ]]'
	done
}
# The same with a heading in the approach that names a severity ("Important context"), whatever the verdict line looks
# like, or with none: the writer reads the code review alone (review-body.md) and the reader the text after the
# boundary line, so the round is unknown when written and when read back, never ready.
for verdict in '**Approach:** Sound' '**Approach:** _Sound_' ''; do
	setup $'### Approach\n\n#### Important context\n\nThe handler is new.'"${verdict:+$'\n\n'$verdict}" \
		$'Looks fine.\n\n**Ready to merge?** Yes'
	run
	expect "approach heading (${verdict:-no verdict}), no severity section in the code review: written unknown, comments" \
		'[[ $rc == 0 && $flag == --comment &&
			$(jq -c "[.source, .counts.open_blocking]" <<<"$record") == "[\"parsed\",null]" && $body == *"Important context"* ]]'
	landed 52 COMMENTED 2026-09-02T10:00:00Z
	echo head2 >"$stub/heads"
	reads_back "approach heading (${verdict:-no verdict}): reads back unknown, not ready" '["run","unknown",[null]]'
done
# --skip-approach: a Critical quoting a verdict line, empty Important and Minor sections, and an empty findings block.
# The block does not show the Critical: it is rejected, and the Critical is kept when written and when read back.
setup 'unused' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`a.js:1` — the verdict is read from a quote.** The doc says:\n\n  > **Approach:** Sound\n\n#### ⚠️ Important (Should Fix)\n*(none found)*\n#### 💡 Minor (Nice to Have)\n*(none found)*\n\n**Ready to merge?** No\n\n```json findings\n[]\n```'
run --skip-approach
expect "skip-approach, a Critical quoting a verdict line: the empty block is rejected, the Critical kept" \
	'[[ $rc == 0 && $flag == --request-changes &&
		$(jq -c "[.source, .counts.critical, .findings[0].file]" <<<"$record") == "[\"parsed\",1,\"a.js\"]" ]] &&
		grep -q "does not match the review" "$stub/out.log"'
landed 53 CHANGES_REQUESTED 2026-09-03T10:00:00Z
echo head2 >"$stub/heads"
reads_back "skip-approach, a Critical quoting a verdict line: read back with its Critical" '["run","early",[1]]'
# A review ending in a Critical section that says none, with a Critical in the block: the footer is not part of the
# code review, so the section is empty, the block is rejected, and the round has no blockers, written and read back.
setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n\n```json findings\n[{"severity":"critical","file":"a.js","line":1,"title":"boom"}]\n```'
run
expect "last section none found, a Critical in the block: parsed, none blocking" \
	'[[ $rc == 0 && $(jq -c "[.source, .counts.open_blocking, .counts.critical]" <<<"$record") == "[\"parsed\",0,0]" ]]'
landed 54 APPROVED 2026-09-04T10:00:00Z
echo head2 >"$stub/heads"
reads_back "last section none found: read back with no blockers" '["run","ready",[0]]'
# An automatic approve needs the check that the open Critical count is known to succeed: when jq fails on it, the
# round posts as comment, even with a clean review whose count is a known 0.
setup $'**Approach:** Sound' "$clean"
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == *'(\$c.critical | type)'* ]] && exit 5; done
exec "$(command -v jq)" "\$@"
S
chmod +x "$stub/bin/jq"
run
expect "the blocker-count check fails: comments, not approve" \
	'[[ $rc == 0 && $flag == --comment && $(jq -r .counts.open_blocking <<<"$record") == 0 ]]'
rm "$stub/bin/jq"
run
expect "the blocker-count check works again: the same review approves" '[[ $rc == 0 && $flag == --approve ]]'
# Only the second check, on the posted record, fails: the event, the marker and round.json all say comment.
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
if [[ "\$*" == *'(\$c.critical | type)'* && "\${*: -1}" == *round.json.posted ]]; then exit 5; fi
exec "$(command -v jq)" "\$@"
S
chmod +x "$stub/bin/jq"
run
expect "only the pre-post blocker-count check fails: event, marker and round.json all say comment" \
	'[[ $rc == 0 && $flag == --comment &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -r .decision) == comment &&
		$(jq -c "[.decision, .preview]" <<<"$record") == "[\"comment\",false]" ]] &&
		grep -q "Critical findings are unknown: posting as comment" "$stub/out.log"'
rm "$stub/bin/jq"
# An automatic approve needs a successful check that the count is 0, not only a number. Round 3 says Yes with F3, a
# Critical, still open (1 blocker, ready_overridden). The lookup of ready_overridden fails: the count check still
# comments. When the first count check wrongly passes too, the final one, on the posted record, does. An approve
# chosen stays.
yes_open=$'**Ready to merge?** Yes\n\n```json findings\n[{"id":"F3","status":"open","severity":"critical","file":"c.js","line":9,"title":"data loss","in_delta":false,"later":false},{"id":"F1","status":"fixed","in_delta":false,"later":false}]\n```'
setup $'**Approach:** Sound' "$yes_open"
two_rounds
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == '.ready_overridden == true' ]] && exit 5; done
exec "$(command -v jq)" "\$@"
S
chmod +x "$stub/bin/jq"
run
expect "the ready_overridden lookup fails, 1 Critical open: comments, not approve" \
	'[[ $rc == 0 && $flag == --comment && $(jq -c "[.source, .counts.open_blocking, .decision]" <<<"$record") == "[\"model\",1,\"comment\"]" ]] &&
		grep -q "But 1 Critical findings are still open: posting as comment" "$stub/out.log"'
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == '.ready_overridden == true' ]] && exit 5; done
if [[ "\$*" == *'(\$c.critical | type)'* && "\${*: -1}" == *round.json ]]; then touch "$stub/forced"; exit 0; fi
exec "$(command -v jq)" "\$@"
S
rm -f "$stub/forced"
run
expect "only the pre-post check sees the 1 open Critical: event, marker and round.json all say comment" \
	'[[ $rc == 0 && $flag == --comment && -f $stub/forced &&
		$(grep -c "Critical findings are still open: posting as comment" "$stub/out.log") == 1 &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c "[.decision, .counts.open_blocking]") == "[\"comment\",1]" &&
		$(jq -c "[.decision, .preview]" <<<"$record") == "[\"comment\",false]" ]]'
rm "$stub/bin/jq"
run --decision approve
expect "1 open blocker, approve chosen: stays an approval" '[[ $rc == 0 && $flag == --approve ]]'

# ── the review is bound to the commit it read
setup $'**Approach:** Sound' "$clean"
run
expect "commit: the review is posted on the reviewed commit, through the review API" '[[ $rc == 0 && $commit == head1 && $flag == --approve ]]'
printf 'head1\nhead2\n' >"$stub/heads"
run
expect "head moved during the review: posted on the reviewed commit, as a comment, not an approval" \
	'[[ $rc == 0 && $commit == head1 && $flag == --comment && $(jq -r .head_sha <<<"$record") == head1 ]]'
expect "head moved during the review: the run and the review say so" \
	'grep -q "The PR moved to head2 during the review; this review covers head1." "$stub/out.log" &&
		[[ $body == *"**Note:** The PR moved to head2 during the review; this review covers head1."* ]]'
run --decision approve
expect "head moved during the review: an explicit approve is a comment too" '[[ $rc == 0 && $commit == head1 && $flag == --comment ]]'
printf 'head1\nhead2\n' >"$stub/heads"
run
jq -n --arg body "$body" --arg commit "$commit" '[{id: 1, user: {login: "me", type: "User"}, state: "COMMENTED",
	commit_id: $commit, submitted_at: "2026-05-01T10:00:00Z", body: $body}]' >"$stub/rest-reviews.json"
echo head2 >"$stub/heads"
run --check
expect "head moved during the review: --check on the new head runs" '[[ $rc == 0 ]] && grep -q "Loop check for round 2: run" "$stub/out.log"'

# A loop warning and a head that moved: the review's head (here the progress lines, which replace the loop line) stays
# first, the note comes right after it.
setup $'**Approach:** Sound' "$clean"
rounds_with 9 12 8 >"$stub/rest-reviews.json"
printf 'head1\nhead2\n' >"$stub/heads"
run
expect "progress lines and moved head: the progress lines first, then the note" \
	'[[ $rc == 0 && $flag == --comment && $(sed -n 3p <<<"$body") == "### Round 4 · since round 3" &&
		$(sed -n 4p <<<"$body") == "open critical: 0 (was 0) · open important: 0 (was 8)"* && -z $(sed -n 5p <<<"$body") &&
		$(sed -n 6p <<<"$body") == "**Note:** The PR moved to head2 during the review; this review covers head1." &&
		-z $(sed -n 7p <<<"$body") && $(sed -n 8p <<<"$body") == "**Approach:** Sound" ]]'

setup $'**Approach:** Sound' "$clean"
touch "$stub/post.fail"
run
expect "the review API fails and no review landed: exit 1, unconfirmed, the record still a preview" \
	'[[ $rc == 1 && $(jq -r .preview <<<"$record") == true ]] &&
		grep -q "could not confirm whether the review was posted; run .gh pr-review rounds https://github.com/o/r/pull/1. before retrying" "$stub/out.log" &&
		! grep -q "nothing was posted" "$stub/out.log"'
# The post request fails; then the reviews change as <program> says, with $p[0] the request and $state its review state.
lost_as() { # jq-program (the history starts empty again)
	echo '[]' >"$stub/rest-reviews.json"
	printf '({APPROVE: "APPROVED", REQUEST_CHANGES: "CHANGES_REQUESTED", COMMENT: "COMMENTED"}[$p[0].event]) as $state\n| %s' \
		"$1" >"$stub/post.lost"
}
# Submitted now: inside the time window the old check trusted, so only the ID, state and body tell them apart.
review_by_me='{id: 99, user: {login: "me", type: "User"}, state: $state, commit_id: $p[0].commit_id,
	submitted_at: (now | todate), body: $p[0].body}'
unconfirmed() { # rc, output and record of a failed post that could not be confirmed
	[[ $rc == 1 && $(jq -r .preview <<<"$record") == true ]] && grep -q "could not confirm whether the review was posted" "$stub/out.log" &&
		! grep -q "Posted →" "$stub/out.log"
}
setup $'**Approach:** Sound' "$clean"
lost_as ". + [$review_by_me]"
run
expect "the review API fails but the review landed: posted, the record finished as posted" \
	'[[ $rc == 0 && $flag == --approve && $(jq -r ".preview, .decision" <<<"$record" | paste -sd, -) == "false,approve" ]] &&
		grep -q "the review is on the PR: it was posted" "$stub/out.log" && grep -q "Posted →" "$stub/out.log"'
lost_as ". + [$review_by_me | .body |= (gsub(\"\\n\"; \"  \\r\\n\") + \"\\n\")]"
run
expect "the review landed, read back with CRLF and trailing spaces: posted" '[[ $rc == 0 ]] && grep -q "it was posted" "$stub/out.log"'
lost_as ". + [$review_by_me | .body = \"<!-- gh-pr-review generated -->\\nanother run's review\"]"
run
expect "another review by this account on this commit, another body: unconfirmed, exit 1, still a preview" 'unconfirmed'
lost_as ". + [$review_by_me | .state = \"COMMENTED\"]"
run
expect "the posted body in another state than the event's: unconfirmed" 'unconfirmed'
lost_as ". + [$review_by_me, ($review_by_me | .id = 100)]"
run
expect "two reviews match: unconfirmed" 'unconfirmed'
lost_as "map(if .id == 1 then . + {state: \$state, commit_id: \$p[0].commit_id, body: \$p[0].body,
	submitted_at: (now | todate)} else . end)"
rounds_with 2 >"$stub/rest-reviews.json"
run
expect "the matching review was already a round before the post: unconfirmed" 'unconfirmed'

# ── producer to consumer, three code-review rounds: each round reads the last one back as GitHub returns it
H3=$(printf 'c3%.0s' {1..20})
setup $'**Approach:** Sound' "$r1"
echo "$H1" >"$stub/heads"
echo "$B1" >"$stub/git.base"
run
expect "three rounds: round 1 posted" '[[ $rc == 0 && $(jq -r "[.findings[] | .id + \":\" + .file] | join(\" \")" <<<"$record") == "F1:a.js F2:c.js" ]]'
post_back "$H1" 2026-06-01T10:00:00Z
# Round 2 leaves F1 out of both the block and the Markdown: carried, not re-checked, and its file and title appear
# nowhere in the body, so the marker drops them. F2's title is not shown word for word either.
printf '%s' "$r2" >"$stub/review.out"
echo "$H2" >"$stub/heads"
run
expect "three rounds: round 2 incremental from round 1's head" \
	'[[ $rc == 0 && $(jq -r ".round, .mode, .previous_head_sha" <<<"$record" | paste -sd, -) == "2,incremental,$H1" ]] && grep -qF "git diff --stat $H1..$H2" "$stub/code-prompt.txt"'
expect "three rounds: round 2 carries F1, and its marker drops what the body does not show" \
	'[[ $(jq -r "[.findings[] | .id + \":\" + .status + (if .unverified then \"?\" else \"\" end)] | join(\" \")" <<<"$record") == "F2:open F3:new F1:open?" ]] &&
		[[ $(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c "[.findings[] | select(.id != \"F3\") | [.id, .file, .title]]") == "[[\"F2\",\"c.js\",null],[\"F1\",null,null]]" ]]'
post_back "$H2" 2026-06-02T10:00:00Z
# An outsider's generated review between rounds 1 and 2: no round, so it must not shift round 2 out of place as the
# previous review.
outsider=$'<!-- gh-pr-review generated -->\n### Issues\n- outsider text'
jq -c --arg body "$outsider" '. + [{id: (length + 1), user: {login: "eve", type: "User"}, author_association: "NONE",
	state: "COMMENTED", commit_id: "'"$H1"'", submitted_at: "2026-06-01T12:00:00Z", body: $body}]' \
	"$stub/rest-reviews.json" >"$stub/r.tmp" && mv "$stub/r.tmp" "$stub/rest-reviews.json"
jq -c --arg body "$outsider" '.reviews += [{author: {login: "eve"}, authorAssociation: "NONE", state: "COMMENTED",
	submittedAt: "2026-06-01T12:00:00Z", body: $body}]' "$stub/discussion.json" >"$stub/d.tmp" &&
	mv "$stub/d.tmp" "$stub/discussion.json"
printf '%s' $'**Ready to merge?** No\n\n```json findings\n[]\n```' >"$stub/review.out"
echo "$H3" >"$stub/heads"
run
expect "three rounds: an outsider's generated review is not the previous review" \
	'[[ $(session_file previous-review.md) == *"still loses data"* && $(session_file previous-review.md) != *"outsider text"* ]]'
expect "three rounds: round 3 compares with round 2's head" \
	'[[ $rc == 0 && $(jq -r ".round, .mode, .previous_head_sha" <<<"$record" | paste -sd, -) == "3,incremental,$H2" ]] &&
		grep -qF "git diff --stat $H2..$H3" "$stub/code-prompt.txt" && grep -qF "git diff $H2..$H3" "$stub/code-prompt.txt"'
expect "three rounds: every carried finding is identifiable, details recovered from round 1" \
	'[[ $(session_file previous-findings.md) == "F2 · critical · c.js:9 · data loss"$'"'"'\n'"'"'"F3 · minor · d.js:4 · typo in a comment"$'"'"'\n'"'"'"F1 · important · a.js:3 · thing breaks" ]]'
expect "three rounds: both blockers still count" '[[ $(jq -r ".counts.open_blocking, .counts.unverified" <<<"$record" | paste -sd, -) == "2,3" ]]'

# ── producer to reader, a later round: round 2 with fixed, declined, carried, new and Later findings, posted with the
# boundary line, read back by rounds with its full marker and with the minimal ones
read_rounds() { # [--json]: rounds over the stub's REST reviews -> $stub/rounds.out
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 "$@" >"$stub/rounds.out" 2>"$stub/out.log") &&
		rc=0 || rc=$?
}
p1=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`a.js:1` — one.**\n#### ⚠️ Important (Should Fix)\n'
p1+=$'- **`b.js:2` — two.**\n- **`c.js:3` — three.**\n#### 💡 Minor (Nice to Have)\n- **`m.js:4` — four.**\n\n'
p1+=$'**Ready to merge?** No\n\n```json findings\n[{"severity":"critical","file":"a.js","line":1,"title":"one"},'
p1+=$'{"severity":"important","file":"b.js","line":2,"title":"two"},{"severity":"important","file":"c.js","line":3,'
p1+=$'"title":"three"},{"severity":"minor","file":"m.js","line":4,"title":"four"}]\n```'
setup $'**Approach:** Sound' "$p1"
echo "$H1" >"$stub/heads"
echo "$B1" >"$stub/git.base"
run
expect "later round read back: round 1 posted, F1–F4" \
	'[[ $rc == 0 && $(jq -c "[.last_ids.F, .counts.open_blocking]" <<<"$record") == "[4,3]" ]]'
post_back "$H1" 2026-07-01T10:00:00Z
# Round 2: F1 fixed, F2 declined with a quote, F3 left out (carried, not re-checked), F4 still open, a new Important
# in d.js (the delta), and an Important outside it filed under Later.
p2=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n#### ⚠️ Important (Should Fix)\n'
p2+=$'- **`d.js:5` — new bug.**\n#### 💡 Minor (Nice to Have)\n- **F4 · `m.js:4`** — still four.\n\n'
p2+=$'<details><summary>Fixed since the last round (2)</summary>\n\n- **F1** — fixed.\n'
p2+=$'- **F2** — declined: "by design" (@bob)\n\n</details>\n\n<details><summary>Later (1)</summary>\n\n'
p2+=$'- **`z.js:9`** — can wait.\n\n</details>\n\n**Ready to merge?** No\n\n```json findings\n'
p2+=$'[{"id":"F1","status":"fixed","in_delta":false,"later":false},'
p2+=$'{"id":"F2","status":"declined","reason":"\\"by design\\" (@bob)","in_delta":false,"later":false},'
p2+=$'{"id":"F4","status":"open","severity":"minor","file":"m.js","line":4,"title":"four","in_delta":false,"later":false},'
p2+=$'{"id":null,"status":"new","severity":"important","file":"d.js","line":5,"title":"new bug","in_delta":true,"later":false},'
p2+=$'{"id":null,"status":"new","severity":"important","file":"z.js","line":9,"title":"can wait","in_delta":false,"later":true}]\n```'
printf '%s' "$p2" >"$stub/review.out"
echo "$H2" >"$stub/heads"
run
expect "later round read back: round 2 written from the block, every status" \
	'[[ $rc == 0 && $(jq -c "[.source, ([.findings[] | .id + \":\" + .status + (if .unverified then \"?\" else \"\" end)] | join(\" \")), (.later | map(.id)), .last_ids, (.counts | [.open_blocking, .critical, .important, .minor, .fixed, .declined])]" <<<"$record") == "[\"model\",\"F1:fixed F2:declined F4:open F5:new F3:open?\",[\"L1\"],{\"F\":5,\"L\":1},[2,0,2,1,1,1]]" ]]'
expect "later round read back: the progress lines, the follow-ups, the approach, then the boundary before the code review" \
	'[[ $(sed -n 3p <<<"$body") == "### Round 2 · since round 1" &&
		$(sed -n 4p <<<"$body") == *"open critical: 0 (was 1) · open important: 2 (was 2)"* &&
		$(sed -n 6p <<<"$body") == "**Follow-ups:** L1 is filed in #77: it does not block this PR." &&
		$(sed -n 8p <<<"$body") == "**Approach:** Sound" && $(sed -n 10p <<<"$body") == "<!-- gh-pr-review:code-review -->" &&
		$(sed -n 11p <<<"$body") == "### Issues" ]]'
post_back "$H2" 2026-07-02T10:00:00Z
full_body="$body"
read_rounds --json
full_rounds=$(cat "$stub/rounds.out")
r2_view() { jq -c '[.records[1] | .source, .counts.open_blocking, .counts.critical, .last_ids.F, .last_ids.L] + [.decision.labels[1], .decision.label]' "$stub/rounds.out"; }
expect "later round read back, full marker: as written, 2 blockers, last_ids F5 and L1" \
	'[[ $rc == 0 && $(r2_view) == "[\"model\",2,0,5,1,\"early\",\"early\"]" ]]'
read_rounds
full_table=$(grep '^2 ' "$stub/rounds.out")
# The same posted body with the minimal marker in place of the full one, with last_ids and without: read from the
# Markdown after the boundary, with the progress line's 2 blockers (the carried F3 is not in the Markdown), and the
# same label. With last_ids the floor is the writer's, F5 and L1; without, every finding the Markdown shows takes a
# new ID after round 1's F4 (F5, F6: never below the writer's), and the Later item reserves L1.
for m in '{"schema":1,"round":2,"findings_dropped":true,"last_ids":{"F":5,"L":1}}~5,1' \
	'{"schema":1,"round":2,"findings_dropped":true}~6,1'; do
	min_body=$(sed "2s/.*/<!-- gh-pr-review:round ${m%%~*} -->/" <<<"$full_body")
	jq -c --arg b "$min_body" '.[1].body = $b' "$stub/rest-reviews.json" >"$stub/r.tmp" && mv "$stub/r.tmp" "$stub/rest-reviews.json"
	read_rounds --json
	expect "later round read back, minimal marker ${m%%~*}: 2 blockers, the same label, last_ids F,L ${m##*~}" \
		'[[ $rc == 0 && $(r2_view) == "[\"backfill\",2,0,${m##*~},\"early\",\"early\"]" &&
			$(jq -c ".records[1] | [.findings_dropped, has(\"findings\")]" "$stub/rounds.out") == "[true,false]" &&
			$(jq -c "[.records[] | .counts.open_blocking]" "$stub/rounds.out") == "$(jq -c "[.records[] | .counts.open_blocking]" <<<"$full_rounds")" ]]'
	read_rounds
	expect "later round read back, minimal marker ${m%%~*}: the table row differs only in IMP and the source" \
		'[[ $rc == 0 && $(grep "^2 " "$stub/rounds.out" | sed "s/  */ /g") == "$(sed "s/  */ /g; s/ 2 1 early model/ 1 1 early backfill/" <<<"$full_table")" ]]'
done

# Rounds 1–2 leave two blockers open (F1, F3). Round 3's record can't be built: it posts as comment, its Markdown
# shows neither blocker, and its minimal marker says it is a later round with an unknown count and no findings list.
# Read back that way, round 4 does not build on it as an empty baseline: it is a full review of the whole PR, as a
# first code review (no previous-round rules, no previous-findings.md), and round 3 counts as unknown, not as 0
# blockers. A full review re-reads the whole PR, so its clean verdict stands: it approves.
setup $'**Approach:** Sound' "$clean"
two_rounds
echo "$H3" >"$stub/heads"
echo "$B1" >"$stub/git.base"
break_record fail
run
expect "record fails in round 3: posted as comment, with a minimal marker of unknown count" \
	'[[ $rc == 0 && $flag == --comment && -z $record &&
		$(sed -n 2p <<<"$body" | sed "s/^<!-- gh-pr-review:round //; s/ -->$//" | jq -c .) == "{\"schema\":1,\"round\":3,\"findings_dropped\":true,\"last_ids\":{\"F\":3,\"L\":0},\"counts\":{\"open_blocking\":null,\"critical\":null,\"important\":null,\"minor\":null}}" ]]'
rm "$stub/bin/jq"
post_back "$H3" 2026-01-03T00:00:00Z
read_rounds --json
expect "record fails in round 3: read back with unknown counts and no findings list" \
	'[[ $rc == 0 && $(jq -c ".records[2] | [.round, .counts.open_blocking, .counts.critical, .findings_dropped, has(\"findings\"), .last_ids.F]" "$stub/rounds.out") == "[3,null,null,true,false,3]" &&
		$(jq -c ".decision.series" "$stub/rounds.out") == "[1,2,null]" ]]'
H4=$(printf 'c4%.0s' {1..20})
echo "$H4" >"$stub/heads"
run
expect "record failed in round 3: round 4 is a full review, not an increment on an empty baseline" \
	'[[ $rc == 0 && $(jq -r ".round, .mode, .mode_reason" <<<"$record" | paste -sd, -) == "4,full,the last round has no record of its findings" ]] &&
		grep -q "mode: full (the last round has no record of its findings)" "$stub/out.log"'
expect "record failed in round 3: round 4 has no previous-round rules and no previous-findings.md" \
	'! grep -q -e "## Previous round" -e "Check every earlier finding" -e "Outside what changed" "$stub/code-prompt.txt" &&
		[[ -z $(session_file previous-findings.md) ]]'
expect "record failed in round 3: round 4, a clean full review, approves" \
	'[[ $flag == --approve && $(jq -c "[.counts.open_blocking, .decision]" <<<"$record") == "[0,\"approve\"]" ]]'
