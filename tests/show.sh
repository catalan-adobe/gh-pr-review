#!/usr/bin/env bash
# Runs `gh pr-review show <PR> --json` against a stub gh: the contract's fields and types, agreement with
# `rounds --json`, each round's review and commits since the previous round, threads, failures and -u.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
stub=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap '[[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
nl=$'\n'

# Round 1 is written as the tool writes it (build_record, the loop facts, marker_line); rounds 2 and 3 are read back
# from their Markdown. Heads: round 2 is 2 commits ahead of round 1, round 3 was force-pushed (diverged).
md="### Approach${nl}**Approach:** Sound${nl}${nl}### Issues${nl}#### 🚨 Critical (Must Fix Before Merge)${nl}*(none found)*"
md+="${nl}#### ⚠️ Important (Should Fix)${nl}- **\`a.js:1\`** — Retry loop writes twice.${nl}"
md+="#### 💡 Minor (Nice to Have)${nl}*(none found)*${nl}### Assessment${nl}**Ready to merge?** No"
LIB_DIR="$root/lib" bash -c 'source "$LIB_DIR/records.sh"
	build_record "{\"round\":1,\"source\":\"model\",\"mode\":\"full\",\"mode_reason\":\"no previous round\",
		\"reviewer\":\"me\",\"model\":\"m\",\"posted_at\":\"2026-01-02T10:00:00Z\",\"base_sha\":\"0000000\",
		\"head_sha\":\"aaaaaaa1\",\"approach\":\"sound\",\"ready\":\"no\",\"decision\":\"comment\",
		\"pr\":{\"host\":\"h\",\"owner\":\"o\",\"repo\":\"r\",\"number\":1}}" \
		"[{\"severity\":\"important\",\"file\":\"a.js\",\"line\":1,\"title\":\"Retry loop writes twice\"}]" null |
		jq ".loop = {label: \"early\", flags: [], decision: \"run\"} | .forced = false" >"$1"
	marker_line "$1" "$2"' _ "$stub/r1.json" "$md" >"$stub/marker1"
body1="<!-- gh-pr-review generated -->${nl}$(cat "$stub/marker1")${nl}${md}"
body2="<!-- gh-pr-review generated -->${nl}${md/Retry loop writes twice/Still writes twice}"
body3="<!-- gh-pr-review generated -->${nl}### Approach${nl}**Approach:** Rethink"
jq -n --arg b1 "$body1" --arg b2 "$body2" --arg b3 "$body3" '[
	{id: 1, body: "plain human review", commit_id: "aaaaaaa1", submitted_at: "2026-01-01T08:00:00Z", user: {login: "carol"}},
	{id: 2, body: $b1, commit_id: "aaaaaaa1", submitted_at: "2026-01-02T10:00:00Z", user: {login: "me"}},
	{id: 3, body: $b2, commit_id: "bbbbbbb2", submitted_at: "2026-01-03T10:00:00Z", user: {login: "me"}},
	{id: 4, body: $b2, commit_id: "bbbbbbb2", submitted_at: "2026-01-03T11:00:00Z", user: {login: "eve"}, author_association: "NONE"},
	{id: 5, body: $b3, commit_id: "ccccccc3", submitted_at: "2026-01-04T10:00:00Z", user: {login: "me"}}]' >"$stub/reviews.json"
# Two pages of threads: open, outdated (its line gone), resolved, and an open one by a deleted account.
thread() { # path line originalLine resolved outdated author count body
	printf '{"path":"%s","line":%s,"originalLine":%s,"isResolved":%s,"isOutdated":%s,"comments":{"totalCount":%s,
		"nodes":[{"author":%s,"body":"%s"}]}}' "$1" "$2" "$3" "$4" "$5" "$7" "$6" "$8"
}
page() { # hasNextPage threads...
	local more="$1"
	shift
	printf '{"data":{"repository":{"nameWithOwner":"O/r","pullRequest":{"body":"The PR.","reviewThreads":{"pageInfo":
		{"hasNextPage":%s,"endCursor":"c"},"nodes":[%s]}}}}}\n' "$more" "$(
		IFS=,
		echo "$*"
	)"
}
{
	page true "$(thread a.js 5 5 false false '{"login":"bob"}' 2 'Why?')" \
		"$(thread b.js null 7 false true '{"login":"carol"}' 1 'Old.')" \
		"$(thread c.js 9 9 true false '{"login":"bob"}' 3 'Done.')"
	page false "$(thread d.js 11 11 false false null 1 'Ghost.')"
} >"$stub/graphql.json"
mkdir -p "$stub/compare"
echo '{"status":"ahead","ahead_by":2,"behind_by":0}' >"$stub/compare/aaaaaaa1...bbbbbbb2"
echo '{"status":"diverged","ahead_by":3,"behind_by":1}' >"$stub/compare/bbbbbbb2...ccccccc3"

# Every call is logged with its GH_TOKEN. The file fail holds a text: the calls whose arguments hold it fail.
cat >"$stub/gh" <<S
#!/usr/bin/env bash
printf '%s|%s\n' "\${GH_TOKEN:--}" "\$(tr '\n' ' ' <<<"\$*")" >>"$stub/gh.log"
if [[ -f "$stub/fail" && "\$*" == *"\$(cat "$stub/fail")"* ]]; then
	echo "gh: HTTP 502" >&2
	exit 1
fi
case "\$*" in
*graphql*) cat "$stub/graphql.json" ;;
"auth token --user alice") echo token-alice ;;
"auth token --user "*) exit 1 ;;
*pulls/1/reviews*) jq 'map(.author_association //= "MEMBER")' "$stub/reviews.json" ;;
*" user --jq"*) echo me ;;
*comments*) echo '[]' ;;
*"pr view"*) echo '{"additions":10,"deletions":2,"changedFiles":3,"headRefOid":"ccccccc3","author":{"login":"bob"}}' ;;
*compare/*)
	f="$stub/compare/\$(sed 's/.*compare\///; s/?.*//' <<<"\$4")"
	[[ -f "\$f" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
	jq "\$6" "\$f" ;;
*) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
S
chmod +x "$stub/gh"

run() { # args... -> sets out (stdout), err (stderr) and rc
	: >"$stub/gh.log"
	out=$(PATH="$stub:$PATH" GH_PR_REVIEW_STATE="$stub/state" GH_PR_REVIEW_USER='' GH_TOKEN='' \
		bash "$root/gh-pr-review" "$@" 2>"$stub/err") && rc=0 || rc=$?
	err=$(cat "$stub/err")
}
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n%s\n' "$out" "$err" | sed 's/^/     | /' | head -40
		fail=1
	fi
}
calls() { grep -c "${1:-.}" "$stub/gh.log" || true; }

# Stray posted.md files in the state folder, which show never reads: round 1's has the GitHub review's first two
# lines and other text (another run's, posted under the same round), round 2's other text altogether.
mkdir -p "$stub/state/h/o/r/1/round-1" "$stub/state/h/o/r/1/round-2"
printf '%s\n' "$body1${nl}(local)" >"$stub/state/h/o/r/1/round-1/posted.md"
printf '%s\n' "<!-- gh-pr-review generated -->${nl}another run" >"$stub/state/h/o/r/1/round-2/posted.md"
find "$stub/state" -type f | sort >"$stub/state.before"

run show https://h/o/r/pull/1 --json
expect "show: runs, prints JSON only" '[[ $rc == 0 && -z $err ]] && jq -e . <<<"$out" >/dev/null'
# The contract's types (dash/README.md, "show <PR> --json"; dash/src/model.rs).
expect "show: top-level fields and types" '[[ $(jq -c "[.schema, .key, .description, (.rounds | type), (.decision | type),
	(.ignored | type), (.threads | type)]" <<<"$out") == "[1,\"h/O/r#1\",\"The PR.\",\"array\",\"object\",\"array\",\"array\"]" ]]'
expect "show: each round's fields have the contract's types" 'jq -e "all(.rounds[];
	(.round | type) == \"number\" and (.posted_at, .head_sha, .reviewer | type) == \"string\"
	and (.source | IN(\"model\", \"parsed\", \"backfill\")) and (.mode | type | IN(\"string\", \"null\"))
	and (.approach | type) == \"string\" and (.ready | type) == \"string\" and (.ready_overridden | type) == \"boolean\"
	and (.code_review | type) == \"boolean\" and (.review_id | type) == \"number\"
	and ([.counts | .open_blocking, .critical, .important, .minor, .new, .fixed, .declined, .regressed, .later,
		.unverified | type] - [\"number\", \"null\"] == [])
	and ((.findings // []) | type) == \"array\" and ((.later // []) | type) == \"array\"
	and (.body | type) == \"string\" and (.commits_since | type | IN(\"number\", \"null\")))" <<<"$out" >/dev/null'
# Every field the dashboard reads, on a round the tool wrote (round 1).
expect "show: round 1 has every field the dashboard reads" '[[ $(jq -c ".rounds[0] | [\"round\", \"posted_at\",
	\"head_sha\", \"reviewer\", \"source\", \"mode\", \"mode_reason\", \"approach\", \"ready\", \"ready_overridden\",
	\"code_review\", \"counts\", \"findings\", \"later\", \"loop\", \"forced\", \"body\", \"commits_since\", \"model\",
	\"review_id\", \"base_sha\", \"previous_head_sha\", \"decision\", \"preview\", \"last_ids\", \"pr\"] - keys" <<<"$out") == "[]" &&
	$(jq -c ".decision | [\"next_round\", \"labels\", \"label\", \"flags\", \"series\", \"decision\", \"reason\",
		\"suggestion\"] - keys" <<<"$out") == "[]" ]]'
threads='["a.js",5,"open","bob",2,"Why?"]
["b.js",7,"outdated","carol",1,"Old."]
["c.js",9,"resolved","bob",3,"Done."]
["d.js",11,"open",null,1,"Ghost."]'
expect "show: threads in all three states, across both pages" \
	'[[ $(jq -c ".threads[] | [.path, .line, .state, .author, .comments, .body]" <<<"$out") == "$threads" ]]'
expect "show: commits since: none for round 1, 2 from GitHub compare, unknown after a force-push" \
	'[[ $(jq -c "[.rounds[].commits_since]" <<<"$out") == "[null,2,null]" ]]'
expect "show: the body is GitHub's review: a stray posted.md with the same first lines and other text is ignored" \
	'[[ $(jq -r ".rounds[0].body" <<<"$out") == "$md" && $(jq -r ".rounds[1].body" <<<"$out") == "${body2#*$nl}" ]]'
expect "show: no gh-pr-review marker in any body" '! jq -r ".rounds[].body" <<<"$out" | grep -q "<!-- gh-pr-review"'
expect "show: read only: the state folder is as it was" '[[ $(find "$stub/state" -type f | sort) == "$(cat "$stub/state.before")" ]]'
# API calls for 3 rounds: login, reviews, PR shape, 3 for lifted_since, GraphQL, and k-1 = 2 compares.
expect "show: 9 gh calls for 3 rounds" '[[ $(calls) == 9 && $(calls compare/) == 2 ]]'
show="$out"

# A posted.md that can't be read changes nothing either.
chmod 000 "$stub/state/h/o/r/1/round-1/posted.md"
run show https://h/o/r/pull/1 --json
chmod 644 "$stub/state/h/o/r/1/round-1/posted.md"
expect "show: an unreadable posted.md: the PR in full, GitHub's body" \
	'[[ $rc == 0 && $(jq -r ".rounds[0].body" <<<"$out") == "$md" ]]'

run rounds https://h/o/r/pull/1 --json
expect "show agrees with rounds --json: same records, decision and ignored" '[[ $rc == 0 &&
	$(jq -cS "{records: [.rounds[] | del(.body, .commits_since)], decision, ignored}" <<<"$show") == "$(jq -cS . <<<"$out")" ]]'
expect "show agrees with rounds --json: same rounds and blocking counts" '[[ $(jq -c "[.records[] | [.round,
	.counts.open_blocking]]" <<<"$out") == "$(jq -c "[.rounds[] | [.round, .counts.open_blocking]]" <<<"$show")" &&
	$(jq -c "[.rounds[].round]" <<<"$show") == "[1,2,3]" &&
	$(jq -c .ignored <<<"$show") == "[{\"login\":\"eve\",\"association\":\"NONE\"}]" ]]'

# Without a state folder: a compare GitHub can't answer is unknown; the same head is 0.
rm -r "$stub/state"
mv "$stub/compare/aaaaaaa1...bbbbbbb2" "$stub/compare/gone"
jq '.[4].commit_id = "bbbbbbb2"' "$stub/reviews.json" >"$stub/r.json"
cp "$stub/reviews.json" "$stub/reviews.saved"
mv "$stub/r.json" "$stub/reviews.json"
run show https://h/o/r/pull/1 --json
expect "show: a failed compare is unknown, an unchanged head is 0 without a call" \
	'[[ $rc == 0 && $(jq -c "[.rounds[].commits_since]" <<<"$out") == "[null,null,0]" && $(calls compare/) == 1 ]]'
expect "show: no state folder made" '[[ ! -e "$stub/state" ]]'
mv "$stub/compare/gone" "$stub/compare/aaaaaaa1...bbbbbbb2"
cp "$stub/reviews.saved" "$stub/reviews.json"

# A PR with no rounds, no threads and no description.
echo '[{"body": "plain human review", "commit_id": "aaaaaaa1", "submitted_at": "2026-01-01T08:00:00Z", "user": {"login": "carol"}}]' \
	>"$stub/reviews.json"
cp "$stub/graphql.json" "$stub/graphql.saved"
echo '{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":{"body":"","reviewThreads":{"nodes":[]}}}}}' >"$stub/graphql.json"
run show https://h/o/r/pull/1 --json
expect "show: no rounds" '[[ $rc == 0 &&
	$(jq -c "[.rounds, .description, .threads, .ignored, (.decision | type)]" <<<"$out") == "[[],null,[],[],\"object\"]" ]]'
expect "show: no rounds, 4 gh calls" '[[ $(calls) == 4 ]]'
cp "$stub/reviews.saved" "$stub/reviews.json"
cp "$stub/graphql.saved" "$stub/graphql.json"

# gh failures: status 1, a message, nothing on stdout.
for what in pulls/1/reviews graphql "pr view" "user --jq"; do
	printf '%s' "$what" >"$stub/fail"
	run show https://h/o/r/pull/1 --json
	expect "show: $what fails: status 1, a message, no output" '[[ $rc == 1 && -z $out && $err == *Error* ]]'
	rm "$stub/fail"
done
echo '{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":null}}}' >"$stub/graphql.json"
run show https://h/o/r/pull/1 --json
expect "show: no such PR: status 1, a message, no output" '[[ $rc == 1 && -z $out && $err == *"could not fetch the description"* ]]'
cp "$stub/graphql.saved" "$stub/graphql.json"

# -u: every call runs with that account's token; an unknown login fails.
run show -u alice https://h/o/r/pull/1 --json
expect "show -u: every gh call uses the account's token" '[[ $rc == 0 && $(grep -vc "^token-alice|" "$stub/gh.log") == 1 ]]'
run show https://h/o/r/pull/1 --json -u nobody
expect "show -u: an unknown login fails" '[[ $rc == 1 && -z $out && $err == *"no gh login for '"'"'nobody'"'"'"* ]]'

run show https://h/o/r/pull/1
expect "show without --json: a usage error that points to rounds" \
	'[[ $rc == 1 && -z $out && $err == *Usage* && $err == *"gh pr-review rounds https://h/o/r/pull/1"* && $(calls) == 0 ]]'
run show --json
expect "show without a PR: a usage error" '[[ $rc == 1 && -z $out && $err == *Usage* ]]'
finished=true
exit "$fail"
