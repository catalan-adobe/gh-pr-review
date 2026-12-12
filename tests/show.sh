#!/usr/bin/env bash
# Runs `gh pr-review show <PR> --json` against a stub gh: the contract's fields and types, agreement with
# `rounds --json`, each round's review and commits since the previous round, threads, failures and -u.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # SC2154: nl, body1, body2 and want1 are tests/lib/show-stub.sh's
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
stub=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

# The stub gh, its test data (want1, body1, body2) and run: tests/lib/show-stub.sh.
# shellcheck source=/dev/null # tests/lib/show-stub.sh, linted on its own
source "$root/tests/lib/show-stub.sh"
show_stub_init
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
expect "show: reads only the public model label" '[[ $(jq -r .rounds[0].model <<<"$out") == "Gemini Neon" ]]'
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
	'[[ $(jq -r ".rounds[0].body" <<<"$out") == "$want1" && $(jq -r ".rounds[1].body" <<<"$out") == "${body2#*$nl}" ]]'
expect "show: a body as the tool posts it: no marker line (header, round marker, code-review boundary), the rest kept" \
	'[[ $(jq -r ".rounds[0].body" <<<"$out") == "$want1" ]] &&
	! jq -r ".rounds[].body" <<<"$out" | grep -q "^<!-- gh-pr-review"'
expect "show: read only: the state folder is as it was" '[[ $(find "$stub/state" -type f | sort) == "$(cat "$stub/state.before")" ]]'
# API calls for 3 rounds: login, reviews, PR shape, 3 for lifted_since, GraphQL, and k-1 = 2 compares.
expect "show: 9 gh calls for 3 rounds" '[[ $(calls) == 9 && $(calls compare/) == 2 ]]'
show="$out"

# Stopped during the thread fetch (the GraphQL call holds until the test lets it go), show leaves no review text in
# its temporary folder. macOS's mktemp prefers its own folder to TMPDIR: a wrapper puts its files in TMPDIR.
mkdir "$stub/tmp" "$stub/tmpbin"
printf '#!/usr/bin/env bash\nif [[ $# == 0 ]]; then exec %q "$TMPDIR/tmp.XXXXXXXXXX"; else exec %q "$@"; fi\n' \
	"$(command -v mktemp)" "$(command -v mktemp)" >"$stub/tmpbin/mktemp"
chmod +x "$stub/tmpbin/mktemp"
touch "$stub/hold"
PATH="$stub/tmpbin:$stub:$PATH" GH_PR_REVIEW_STATE="$stub/state" GH_PR_REVIEW_USER='' GH_TOKEN='' TMPDIR="$stub/tmp" \
	bash "$root/gh-pr-review" show https://h/o/r/pull/1 --json >/dev/null 2>&1 &
pid=$!
for _ in $(seq 100); do
	[[ ! -f "$stub/held" ]] || break
	sleep 0.1
done
held=false
[[ ! -f "$stub/held" ]] || held=true
kill -TERM "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
rm -f "$stub/hold" "$stub/held"
out="" err=""
expect "show stopped during the thread fetch: no review text left in TMPDIR" \
	'[[ $held == true && -z $(grep -rl "Retry loop writes twice" "$stub/tmp") ]]'

# A bare PR number costs one more call: resolve_target reads the repository of the clone (gh repo view).
run show 7 --json
expect "show 7: 10 gh calls for 3 rounds (K + 7), one of them gh repo view" \
	'[[ $rc == 0 && $(jq -r .key <<<"$out") == "h/O/r#7" && $(calls) == 10 && $(calls "repo view") == 1 ]]'

# GH_HOST names the clone's host for a bare number: gh gets it as it takes it, as host_key gives it.
GH_HOST=GHE.example.com:443 run show 7 --json
expect "show 7 with GH_HOST=GHE.example.com:443: gh repo view gets GH_HOST=ghe.example.com" \
	'[[ $rc == 0 && $(cat "$stub/repo-view.host") == ghe.example.com ]]'

# A PR URL with https's default port, or capitals: every gh call gets the host as gh takes it, as host_key gives it
# (lowercase, no :443), and so does the key. A backfilled round names the host as given, as the record a run writes
# does.
for host in GHE.example.com:443 GHE.EXAMPLE.COM; do
	run show "https://$host/o/r/pull/1" --json
	expect "show $host: the PR in full, every gh call on ghe.example.com" \
		'[[ $rc == 0 && $(jq -r .key <<<"$out") == "ghe.example.com/O/r#1" && $(jq ".rounds | length" <<<"$out") == 3 &&
			$(gh_hosts "$stub/gh.log") == ghe.example.com ]]'
	expect "show $host: a backfilled round's pr.host is $host, as given" \
		'[[ $(jq -r ".rounds[1] | .source, .pr.host" <<<"$out" | paste -sd, -) == "backfill,$host" ]]'
done

# A posted.md that can't be read changes nothing either.
chmod 000 "$stub/state/h/o/r/1/round-1/posted.md"
run show https://h/o/r/pull/1 --json
chmod 644 "$stub/state/h/o/r/1/round-1/posted.md"
expect "show: an unreadable posted.md: the PR in full, GitHub's body" \
	'[[ $rc == 0 && $(jq -r ".rounds[0].body" <<<"$out") == "$want1" ]]'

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
run show -u alice https://github.com/o/r/pull/1 --json
expect "show -u: every gh call uses the account's token" '[[ $rc == 0 && $(grep -vc "^token-alice|" "$stub/gh.log") == 1 ]]'
run show https://h/o/r/pull/1 --json -u nobody
expect "show -u: an unknown login fails" '[[ $rc == 1 && -z $out && $err == *"no gh login for '"'"'nobody'"'"'"* ]]'
# -u selects a login of the PR's host (README): for a github.com PR, or a bare number, a github.com login, looked up
# there whatever host GH_HOST names, with a port or not.
for target in https://github.com/o/r/pull/1 7; do
	GH_HOST=GHE.example.com:443 run show -u alice "$target" --json
	expect "show -u alice $target with GH_HOST=GHE.example.com:443: the github.com login's token, every gh call" \
		'[[ $rc == 0 && $(jq ".rounds | length" <<<"$out") == 3 && $(grep -vc "^token-alice|" "$stub/gh.log") == 1 &&
			$(grep -c "|auth token --hostname github.com --user alice $" "$stub/gh.log") == 1 ]]'
done
# For a PR URL on another host, the login gh has there (as gh_api_host spells the host), whatever GH_HOST names: every
# call to that host has its token, the one gh reads for it (GH_ENTERPRISE_TOKEN). The dashboard shows a PR this way,
# with the account that listed it.
GH_HOST=github.com run show -u gm https://GHE.example.com:443/o/r/pull/1 --json
expect "show -u gm for a PR on GHE.example.com:443: gm's token on ghe.example.com, every gh call" \
	'[[ $rc == 0 && $(jq ".rounds | length" <<<"$out") == 3 && $(jq -r .key <<<"$out") == "ghe.example.com/O/r#1" &&
		$(grep -c "|auth token --hostname ghe.example.com --user gm $" "$stub/gh.log") == 1 &&
		$(grep -vc "|auth token " "$stub/gh.hosts.log") -gt 0 &&
		$(grep -v "|auth token " "$stub/gh.hosts.log" | grep -vc "^ghe.example.com|token-gm|") == 0 ]]'
run show -u alice https://ghe.example.com/o/r/pull/1 --json
expect "show -u alice for a PR on ghe.example.com, where alice has no login: status 1, a message, no output" \
	'[[ $rc == 1 && -z $out && $err == *"no gh login for '"'"'alice'"'"' on ghe.example.com"* &&
		$(grep -vc "|auth token " "$stub/gh.log") == 0 ]]'
# The same lookup with the real gh, offline: its only login is the fixture's, a made-up token for alice on github.com,
# in a config folder of the test's; no token of the caller's.
if real_gh=$(command -v gh); then
	mkdir -p "$stub/gh-config"
	printf '%s\n' 'github.com:' '    users:' '        alice:' '            oauth_token: fixture-github-token' \
		'    git_protocol: https' '    oauth_token: fixture-github-token' '    user: alice' >"$stub/gh-config/hosts.yml"
	out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN HOME="$stub" \
		GH_CONFIG_DIR="$stub/gh-config" GH_HOST=GHE.example.com:443 PATH="$(dirname "$real_gh"):$PATH" \
		bash -c 'source "$1/lib/common.sh" && use_gh_user alice && printf "%s\n" "$GH_TOKEN"' _ "$root" 2>&1) &&
		rc=0 || rc=$?
	err=""
	expect "real gh, offline: use_gh_user alice with GH_HOST=GHE.example.com:443 gets the github.com login's token" \
		'[[ $rc == 0 && $out == fixture-github-token ]]'
else
	echo "skip real gh, offline: use_gh_user alice with GH_HOST=GHE.example.com:443 gets the github.com login's" \
		"token: gh is not installed"
fi

run show https://h/o/r/pull/1
expect "show without --json: a usage error that points to rounds" \
	'[[ $rc == 1 && -z $out && $err == *Usage* && $err == *"gh pr-review rounds https://h/o/r/pull/1"* && $(calls) == 0 ]]'
run show --json
expect "show without a PR: a usage error" '[[ $rc == 1 && -z $out && $err == *Usage* ]]'
finished=true
exit "$fail"
