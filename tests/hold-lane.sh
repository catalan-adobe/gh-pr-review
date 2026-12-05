#!/usr/bin/env bash
# Runs `gh pr-review hold`, `unhold` and `lane` against a stub of the dashboard's binary, which logs what it is asked
# (config-edit and its arguments): the keys the PRs become, the ops, usage errors, the listings read from the config, and
# which binary runs the edit (dash_tool_bin). The edits themselves are the binary's: dash/src/organize.rs and
# dash/tests/organize.rs, which runs these commands with the real binary. TEST_BASH: the bash that runs the commands
# (default the one on PATH); /bin/bash on macOS is 3.2, whose set -u fails on an empty array's "${a[@]}".
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_PR_REVIEW_DASH
stub=$(mktemp -d)
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '     | %s\n' "$out" "$err"
		fail=1
	fi
}

# The stub binary: --version prints <version> (stub.version), anything else is logged, one argument per line and a
# blank line after, and prints "edited" (exits with stub.rc's status, 0 without one).
mkdir -p "$stub/bin" "$stub/config/gh-pr-review" "$stub/data"
cat >"$stub/dash" <<'S'
#!/usr/bin/env bash
dir=$(dirname "$0")
if [[ "$1" == --version ]]; then echo "gh-pr-review-dash $(cat "$dir/stub.version" 2>/dev/null || echo 0.0.0)"; exit 0; fi
printf '%s\n' "$@" "" >>"$dir/calls.log"
echo edited
exit "$(cat "$dir/stub.rc" 2>/dev/null || echo 0)"
S
chmod +x "$stub/dash"
# gh, for a bare number: gh repo view, inside a clone or not (gh.fail).
cat >"$stub/bin/gh" <<'S'
#!/usr/bin/env bash
[[ -e "$(dirname "$0")/gh.fail" ]] && exit 1
case "$*" in
"repo view --json owner,name,url") echo '{"owner": {"login": "Acme"}, "name": "widgets", "url": "https://GitHub.com/Acme/widgets"}' ;;
*) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
S
chmod +x "$stub/bin/gh"
run() { # args → out, err, rc; the stub's calls in $stub/calls.log (emptied first)
	: >"$stub/calls.log"
	out=$(PATH="$stub/bin:$PATH" XDG_CONFIG_HOME="$stub/config" XDG_DATA_HOME="$stub/data" \
		GH_PR_REVIEW_DASH="${dash-$stub/dash}" "${TEST_BASH:-bash}" "$root/gh-pr-review" "$@" 2>"$stub/err") && rc=0 || rc=$?
	err=$(cat "$stub/err")
}
# What the stub was asked, one call per line, its arguments joined by "|".
calls() { awk 'BEGIN { RS = ""; FS = "\n" } { line = $1; for (i = 2; i <= NF; i++) line = line "|" $i; print line }' \
	"$stub/calls.log"; }

# ── PRs become keys ──
run hold https://github.com/acme/widgets/pull/813 GHE.Example.com:443/core/api#041 https://ghe.example.com:8443/o/r/pull/7/
expect "hold: a URL, a key (its host as status prints it, the number without zeros), a URL with a port" \
	'[[ $rc == 0 && $out == edited && $(calls) == "config-edit|--|hold|github.com/acme/widgets#813|ghe.example.com/core/api#41|ghe.example.com:8443/o/r#7" ]]'
A=github.com/acme/widgets#813
run hold https://github.com/acme/widgets/pull/813/files "https://github.com/acme/widgets/pull/813#issuecomment-123" \
	"https://github.com/acme/widgets/pull/813?w=1" github.com/acme/widgets#00813
expect "hold: a URL of any page of the PR (/files, #anchor, ?query), a key with zeros, as one key" \
	'[[ $rc == 0 && $(calls) == "config-edit|--|hold|$A|$A|$A|$A" ]]'
run hold https://github.com/acme/widgets/pull/813x
expect "hold: a URL whose number runs on is not a PR" '[[ $rc == 1 && ! -s "$stub/calls.log" ]]'
run hold 00813
expect "hold: a bare number with zeros is the PR without them" \
	'[[ $rc == 0 && $(calls) == "config-edit|--|hold|github.com/Acme/widgets#813" ]]'
run hold 813 --note "after the storage migration"
expect "hold: a bare number in a clone (gh repo view), and a note" \
	'[[ $rc == 0 && $(calls) == "config-edit|--note|after the storage migration|--|hold|github.com/Acme/widgets#813" ]]'
touch "$stub/bin/gh.fail"
run hold 813
expect "hold: a bare number outside a clone fails, and edits nothing" \
	'[[ $rc == 1 && $err == "Error: a bare PR number only works inside a repo clone."* && ! -s "$stub/calls.log" ]]'
rm "$stub/bin/gh.fail"
run hold github.com/acme/widgets#813 acme/widgets#2
expect "hold: one argument that is not a PR edits nothing" \
	'[[ $rc == 1 && $err == "Error: expected a PR URL, a key (host/owner/repo#N) or a PR number, got: acme/widgets#2" &&
		! -s "$stub/calls.log" ]]'
run unhold https://github.com/acme/widgets/pull/813
expect "unhold: the key" '[[ $rc == 0 && $(calls) == "config-edit|--|unhold|github.com/acme/widgets#813" ]]'

# ── lane ──
while IFS='~' read -r args want; do
	# shellcheck disable=SC2086 # the words of the line, a quoted lane name aside (eval)
	eval "run lane $args"
	expect "lane $args" '[[ $rc == 0 && $(calls) == "$want" ]]'
done <<T
set "Storage v2" $A https://github.com/acme/api/pull/5~config-edit|--|lane-set|Storage v2|$A|github.com/acme/api#5
unset $A~config-edit|--|lane-unset|$A
new Proxy~config-edit|--|lane-new|Proxy
rename Proxy "The proxy"~config-edit|--|lane-rename|Proxy|The proxy
delete Proxy~config-edit|--|lane-delete|Proxy
move Proxy 2~config-edit|--|lane-move|Proxy|2
hold Proxy --note "after Q1"~config-edit|--note|after Q1|--|lane-hold|Proxy
hold --note "after Q1" -- --Proxy~config-edit|--note|after Q1|--|lane-hold|--Proxy
unhold Proxy~config-edit|--|lane-unhold|Proxy
T
while IFS='~' read -r args why; do
	eval "run $args"
	expect "usage: $args: $why" '[[ $rc == 2 && ! -s "$stub/calls.log" ]]'
done <<'T'
lane set Storage~a lane and no PR
lane unset~no PR
lane new~no lane
lane rename Proxy~no new name
lane move Proxy~no position
lane hold~no lane
lane frob~no such command
lane --json x~--json lists
hold --json github.com/a/b#1~--json lists
hold --note x~a note without a PR
hold --frob~no such option
unhold~no PR
T
echo 3 >"$stub/stub.rc"
run lane delete Nope
expect "the binary's status is the command's" '[[ $rc == 3 && $out == edited ]]'
rm "$stub/stub.rc"

# ── Listings: read from the config, without the binary ──
cat >"$stub/config/gh-pr-review/config.json" <<'C'
{
  "hold": [{"pr": "github.com/acme/widgets#813", "note": "after the migration", "since": "2026-12-01"},
    {"pr": "github.com/acme/api#5"}],
  "lanes": [{"name": "Storage", "prs": ["github.com/acme/api#7"], "hold": {"note": "Q1", "since": "2026-12-02"}},
    {"name": "Proxy", "prs": []}, {"name": "Docs"}]
}
C
run hold
want="github.com/acme/widgets#813  since 2026-12-01  after the migration
github.com/acme/api#5
lane Storage (1 PRs)  since 2026-12-02  Q1"
expect "hold: the held PRs, then the held lanes" '[[ $rc == 0 && "$out" == "$want" && ! -s "$stub/calls.log" ]]'
run hold --json
expect "hold --json: {hold, lanes}" \
	'[[ $rc == 0 && $(jq -c "[(.hold | length), .lanes[0].name, .lanes[0].prs, (.lanes | length)]" <<<"$out") == "[2,\"Storage\",[\"github.com/acme/api#7\"],1]" ]]'
run lane
want="Storage  on hold: Q1
  github.com/acme/api#7
Proxy
Docs"
expect "lane: the lanes in order, their PRs under them" '[[ $rc == 0 && "$out" == "$want" ]]'
run lane --json
expect "lane --json: each lane with its PRs ([] when missing) and hold" \
	'[[ $(jq -c "map([.name, (.prs | length), (.hold != null)])" <<<"$out") == "[[\"Storage\",1,true],[\"Proxy\",0,false],[\"Docs\",0,false]]" ]]'
echo '{"lanes": {"Storage": []}}' >"$stub/config/gh-pr-review/config.json"
run lane
expect "lane: lanes of another shape are refused" '[[ $rc == 1 && $err == "Error: the config'"'"'s hold must be"* ]]'
echo '{"lanes": "[{\"name\": \"ghost\"}]"}' >"$stub/config/gh-pr-review/config.json"
run lane --json
expect "lane: lanes written as a JSON string are refused, as the writer refuses them" '[[ $rc == 1 && -z "$out" ]]'
for bad in '{"hold": null}' '{"lanes": [{"name": "x", "prs": null}]}'; do
	echo "$bad" >"$stub/config/gh-pr-review/config.json"
	run hold
	expect "hold: $bad is refused, as the writer refuses it" '[[ $rc == 1 ]]'
done
printf '{"lanes": []}\n{"lanes": [{"name": "x"}]}\n' >"$stub/config/gh-pr-review/config.json"
run lane --json
expect "lane: two JSON documents are not a config" '[[ $rc == 1 && -z "$out" && $err == "Error: invalid config file"* ]]'
echo '{"ignore": []}' >"$stub/config/gh-pr-review/config.json"
run lane --json
expect "lane: a config without lanes has none" '[[ $rc == 0 && $out == "[]" ]]'
rm "$stub/config/gh-pr-review/config.json"
run hold
expect "hold: no config, no holds" '[[ $rc == 0 && -z "$out" ]]'

# ── What status reads of them (status_org): a PR in two lanes by hand is in the first, and only its hold holds it ──
org() { jq -nc -L "$root/lib" "include \"status\"; $1 | status_org | $2"; }
two='{lanes: [{name: "Active", prs: ["github.com/a/b#1"]}, {name: "Later", prs: ["github.com/A/b#1"], hold: {}}]}'
expect "status_org: the first lane wins, and the second's hold does not hold the PR" \
	'[[ $(org "$two" "[.lane_of[\"github.com/a/b#1\"], .held[\"github.com/a/b#1\"], .twice]") == "[\"Active\",null,[\"github.com/a/b#1\"]]" ]]'
expect "status_org: the first lane's hold holds it" \
	'[[ $(org "$two | .lanes |= reverse" ".held[\"github.com/a/b#1\"].lane") == "\"Later\"" ]]'
expect "status_org: a hold of its own wins over its lane's" \
	'[[ $(org "$two | .lanes |= reverse | .hold = [{pr: \"github.com/a/b#1\", note: \"mine\"}]" ".held[\"github.com/a/b#1\"] | [.note, .lane]") == "[\"mine\",null]" ]]'

# ── Which binary makes the edit (dash_tool_bin) ──
want=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$root/dash/Cargo.toml" | head -1)
managed=$stub/data/gh-pr-review/bin/gh-pr-review-dash
mkdir -p "$(dirname "$managed")"
cp "$stub/dash" "$managed"
echo "$want" >"$(dirname "$managed")/stub.version"
: >"$(dirname "$managed")/calls.log"
dash="" run lane new X
expect "binary: the managed one, of this checkout's version" \
	'[[ $rc == 0 && $(grep -c lane-new "$(dirname "$managed")/calls.log") == 1 ]]'
dash=$stub/nope run lane new X
expect "binary: GH_PR_REVIEW_DASH that is not an executable file is an error" \
	'[[ $rc == 1 && $err == "Error: GH_PR_REVIEW_DASH is not an executable file: $stub/nope" ]]'

finished=true
exit "$fail"
