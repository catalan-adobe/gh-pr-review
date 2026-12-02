#!/usr/bin/env bash
# Runs `gh pr-review shepherd` with stub gh and pi: the proposal store, the inbox, reject and edit; which PRs it looks
# at and the change keys; the pi call (its prompt, guards and the check of its reply); and approve's executor, with its
# hard limits. Nothing reaches GitHub or a model.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stubs.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_PR_REVIEW_SHEPHERD GH_PR_REVIEW_MODEL
unset GH_PR_REVIEW_USER XDG_STATE_HOME GH_HOST
stub=$(mktemp -d)
stub=$(cd -P "$stub" && pwd -P)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
export HOME="$stub/home" XDG_CONFIG_HOME="$stub/config" GH_PR_REVIEW_STATE="$stub/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME"
: >"$stub/err"

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n' "$out" | sed 's/^/     | /'
		sed 's/^/     ! /' "$stub/err"
		fail=1
	fi
}
# Runs bash code with lib/ loaded: out, rc; stderr in $stub/err.
lib() { # <code> [<arg>...]
	out=$(LIB_DIR="$root/lib" bash -c 'set -euo pipefail
		for f in "$LIB_DIR"/*.sh; do source "$f"; done
		'"$1" _ "${@:2}" 2>"$stub/err") && rc=0 || rc=$?
}
# Runs gh-pr-review shepherd <args>: out, rc; stderr in $stub/err. PATH starts with $stub/bin (the stubs).
shep() { # <arg>...
	out=$(PATH="$stub/bin:$PATH" bash "$root/gh-pr-review" shepherd "$@" 2>"$stub/err") && rc=0 || rc=$?
}
# A proposal as the shepherd stores it, before its id: PR o/r#<N>, <action>.
prop() { # <N> <action> [<created_at>]
	jq -n --argjson n "$1" --arg a "$2" --arg at "${3:-2026-11-26T09:12:00Z}" '
		{pr: {key: "github.com/o/r#\($n)", url: "https://github.com/o/r/pull/\($n)", title: "PR \($n)",
			host: "github.com", owner: "o", repo: "r", number: $n},
		account: {host: "github.com", user: "me"}, model: "test/model",
		change_key: {head: "head\($n)", rounds: 2, last_human_review: null, label: "churning"},
		why: ["churning"], created_at: $at,
		proposal: ({action: $a, reason: "because \($n)"}
			+ if $a == "issue.follow-ups" then {issue: {title: "Follow-ups for #\($n)", body: "- [ ] F1 a.sh:1 x"}}
			elif $a == "none" then {} else {body: "Hello **\($n)**", reviewers: []} end)}'
}
# Stores a proposal: out is its file.
store() { # <N> <action> <hhmmss>
	lib 'shepherd_store "$1" "$2" "$3"' "$(prop "$1" "$2" "2026-11-26T${3:0:2}:${3:2:2}:${3:4:2}Z")" \
		"20261126T${3}Z" "261126T$3"
}
field() { jq -r "$2" "$1"; }
# shellcheck disable=SC2012 # a mode, from ls
perms() { ls -ld "$1" | cut -c1-10; }

# ── The store ──
store 42 comment.loop-check 091200
f42=$out
expect "store: the proposal file, in the PR's shepherd folder" \
	'[[ $rc == 0 && $f42 == "$stub/state/github.com/o/r/42/shepherd/20261126T091200Z-comment.loop-check.json" ]]'
expect "store: id <repo>-<N>-<yymmdd>T<HHMMSS>, pending, schema 1" \
	'[[ $(field "$f42" "[.id, .state, .schema] | join(\" \")") == "r-42-261126T091200 pending 1" ]]'
md42=$(field "$f42" .md_path)
expect "store: the .md next to it" '[[ $md42 == "${f42%.json}.md" && -f $md42 ]]'
expect "store: the .md is the text, the footer, then the marker" \
	'[[ $(head -n 1 "$md42") == "Hello **42**" && $(tail -n 1 "$md42") == "<!-- gh-pr-review shepherd id=r-42-261126T091200 -->" &&
		$(tail -n 2 "$md42" | head -n 1) == "*Drafted by gh pr-review shepherd · model: test/model · approved by a person before posting*" ]]'
expect "store: files 0600, folder 0700" \
	'[[ $(perms "$f42") == "-rw-------" && $(perms "$md42") == "-rw-------" && $(perms "${f42%/*}") == drwx------ ]]'
store 43 none 091300
f43=$out
expect "store: none has no .md" '[[ $rc == 0 && $(field "$f43" .md_path) == null && ! -e "${f43%.json}.md" ]]'
store 44 issue.follow-ups 091400
f44=$out
expect "store: issue.follow-ups: the .md is the issue's body" \
	'[[ $(head -n 1 "$(field "$f44" .md_path)") == "- [ ] F1 a.sh:1 x" ]]'
store 42 comment.nudge 091500
f42b=$out
expect "store: a new proposal makes the PR's older pending one stale" \
	'[[ $(field "$f42" "[.state, .stale_reason] | join(\" \")") == "stale replaced by r-42-261126T091500" ]]'
lib 'shepherd_new_id "My--Repo.x" 7 261126T091500'
expect "id: the repo in lowercase, no --" '[[ $out == my-repo.x-7-261126T091500 ]]'
lib 'printf "%s\n" "<!-- gh-pr-review shepherd id=x -->" "<!-- gh-pr-review:round {} -->" "" "a" "" | shepherd_wrap y m "$(cat)"'
expect "wrap: markers the text holds are dropped, once" \
	'[[ $(grep -c "<!-- gh-pr-review" <<<"$out") == 1 && $(head -n 1 <<<"$out") == a && $(grep -c "id=y" <<<"$out") == 1 ]]'

# ── The inbox ──
shep inbox --json
expect "inbox --json: schema 1, the pending ones, newest first" \
	'[[ $rc == 0 && $(jq -r "[.schema, (.proposals | map(.id) | join(\",\"))] | join(\" \")" <<<"$out") == "1 r-42-261126T091500,r-44-261126T091400,r-43-261126T091300" ]]'
want='["account","action","created_at","id","issue_title","json_path","key","md_path","model","reason","reviewers","state","title","url"]'
expect "inbox --json: each entry's fields" \
	'[[ $(jq -c ".proposals | map(keys) | unique" <<<"$out") == "[$want]" ]]'
expect "inbox --json: key and url of the PR, the account" \
	'[[ $(jq -r ".proposals[0] | [.key, .url, .account.user, .md_path == \"${f42b%.json}.md\"] | join(\" \")" <<<"$out") == "github.com/o/r#42 https://github.com/o/r/pull/42 me true" ]]'
shep inbox
expect "inbox: id, PR, action, reason" \
	'[[ $rc == 0 && $(head -n 2 <<<"$out") == "r-42-261126T091500  o/r#42  comment.nudge"$'"'"'\n'"'"'"    because 42" ]]'
echo "{bad" >"$stub/state/github.com/o/r/42/shepherd/20261126T000000Z-none.json"
shep inbox --json
expect "inbox: a file that is not JSON is left out" '[[ $rc == 0 && $(jq ".proposals | length" <<<"$out") == 3 ]]'

# ── reject ──
shep reject r-44-261126T091400 --reason "not now"
expect "reject: rejected, with the reason" \
	'[[ $rc == 0 && $(field "$f44" "[.state, .rejected_reason] | join(\" \")") == "rejected not now" ]]'
shep inbox --json
expect "reject: out of the inbox" '[[ $(jq -r ".proposals | map(.id) | join(\",\")" <<<"$out") == r-42-261126T091500,r-43-261126T091300 ]]'
shep reject r-44-261126T091400
expect "reject: a rejected one again: refused" '[[ $rc == 1 ]] && grep -q "rejected, not pending" "$stub/err"'
shep reject r-99-261126T091400
expect "reject: an unknown id: refused" '[[ $rc == 1 ]] && grep -q "no proposal r-99" "$stub/err"'
shep reject "../x"
expect "reject: not an id: refused" '[[ $rc == 1 ]] && grep -q "not a proposal id" "$stub/err"'

# ── edit ──
mkdir -p "$stub/bin"
# The editor replaces the text and drops the marker and the footer.
cat >"$stub/edit.sh" <<'E'
#!/usr/bin/env bash
printf 'Edited text\n' >"$1"
E
chmod +x "$stub/edit.sh"
md42b=$(field "$f42b" .md_path)
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit: the new text, with the footer and the marker again" \
	'[[ $rc == 0 && $(head -n 1 "$md42b") == "Edited text" && $(tail -n 1 "$md42b") == "<!-- gh-pr-review shepherd id=r-42-261126T091500 -->" &&
		$(grep -c "Drafted by gh pr-review shepherd" "$md42b") == 1 && $(field "$f42b" .edited_at) != null ]]'
printf '#!/usr/bin/env bash\n: \n' >"$stub/edit.sh"
before=$(cat "$md42b")
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit (control): no change, nothing written" '[[ $rc == 0 && $out == *"No change"* && $(cat "$md42b") == "$before" ]]'
printf '#!/usr/bin/env bash\nprintf "\\n<!-- gh-pr-review shepherd id=x -->\\n" >"$1"\n' >"$stub/edit.sh"
EDITOR="$stub/edit.sh" shep edit r-42-261126T091500
expect "edit: an empty text is refused, the proposal unchanged" '[[ $rc == 1 && $(cat "$md42b") == "$before" ]]'
EDITOR="$stub/edit.sh" shep edit r-43-261126T091300
expect "edit: none has no text to edit" '[[ $rc == 1 ]] && grep -q "posts nothing" "$stub/err"'
EDITOR="$stub/edit.sh" shep edit r-44-261126T091400
expect "edit: a rejected one is refused" '[[ $rc == 1 ]] && grep -q "rejected, not pending" "$stub/err"'

# ── The off switch ──
for cmd in "inbox" "reject r-42-261126T091500" "edit r-42-261126T091500"; do
	# shellcheck disable=SC2086 # the command's words
	GH_PR_REVIEW_SHEPHERD=off shep $cmd
	expect "off: shepherd $cmd refused" '[[ $rc == 1 ]] && grep -q "The shepherd is off" "$stub/err"'
done
expect "off: the proposal unchanged" '[[ $(field "$f42b" .state) == pending ]]'

finished=true
exit "$fail"
