#!/usr/bin/env bash
# Runs the post block of gh-pr-review against a stub gh, under the script's own shell options. The run has a valid
# round record with no open finding unless a test passes "none", "broken" (the final record build fails), "empty"
# (round.json is empty by the time the post block runs) or a record of its own, as JSON.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stubs, nor a real gh by mistake.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
stub=$(mktemp -d)
{
	cat "$root"/lib/*.sh
	sed -n '/^# ── post/,/^# ── run folder/p' "$root/gh-pr-review"
} >"$stub/post.sh"
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

check() { # name review author me decision approach-verdict expected-flag [code-review, default: review] [record: none]
	cat >"$stub/gh" <<S
#!/usr/bin/env bash
case "\$*" in
*"--method POST"*)
	while [[ \$# -gt 0 ]]; do [[ "\$1" == --input ]] && cp "\$2" "$stub/posted.json" &&
		jq -r '"--" + (.event | ascii_downcase | sub("_"; "-"))' "\$2" >"$stub/flag"; shift; done ;;
*/reviews*) echo '[]' ;;
*"pr view"*) echo '{"headRefOid":"h1"}' ;;
api*) echo "$4" ;;
esac
S
	chmod +x "$stub/gh"
	local got record="$stub/round.json"
	rm -f "$stub/flag" "$stub/posted.json"
	echo '{"schema":1,"round":1,"counts":{"open_blocking":0}}' >"$record"
	[[ "${9:-}" == none ]] && record=""
	# broken: the record is there when the run decides, and the final build of the posted record fails.
	[[ "${9:-}" == broken ]] && echo 'not json' >"$record"
	[[ "${9:-}" == empty ]] && : >"$record"
	# A record of its own: the test's JSON.
	[[ "${9:-}" == "{"* ]] && printf '%s\n' "$9" >"$record"
	PATH="$stub:$PATH" LIB_DIR="$root/lib" bash -c 'set -euo pipefail; POST_TO_PR=true YES=true DECISION="$1" REVIEW="$2" CODE_REVIEW="$6" PR_AUTHOR="$3" APPROACH_VERDICT="$5" PR_NUM=1 GH_HOST_NAME=h GH_API_HOST=h OWNER=o REPO=r ROUND=1 ROUND_IDS="[]" HEAD_SHA=h1 RECORD_FILE="$7" SESSION_DIR="$8"; source "$4"' _ "$5" "$2" "$3" "$stub/post.sh" "$6" "${8-$2}" "$record" "$stub" >"$stub/out.log" 2>&1 &&
		got=$(cat "$stub/flag" 2>/dev/null) || got="(exit failed)"
	if [[ "$got" == "$7" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$got', want '$7'"
		tail -3 "$stub/out.log"
		fail=1
	fi
}

check "no" '**Ready to merge?** No' bob me '' '' --request-changes
check "yes" '**Ready to merge?** Yes' bob me '' '' --approve
check "yes with fixes" '**Ready to merge?** Yes with fixes' bob me '' '' --approve
check "bold value" '**Ready to merge?** **No**' bob me '' '' --request-changes
check "missing" 'no assessment here' bob me '' '' --comment
check "quoted yes then final no" $'Ready to merge? Yes\n**Ready to merge?** No' bob me '' '' --request-changes
check "own PR" '**Ready to merge?** Yes' me me '' '' --comment
check "explicit flag" 'x' bob me request-changes '' --request-changes
check "rethink" '**Approach:** Rethink' bob me '' rethink --request-changes
check "questionable + yes" '**Ready to merge?** Yes' bob me '' questionable --approve
check "rethink + explicit" 'x' bob me comment rethink --comment
check "rethink own PR" 'x' me me '' rethink --comment
check "approach quotes merge" $'quote: ready to merge yes\n**Ready to merge?** No' bob me '' sound --request-changes
check "approach line cannot approve" $'**Approach:** Questionable\nReady to merge: yes' bob me '' questionable --comment 'review without a verdict'
check "yes comma fixes" '**Ready to merge?** Yes, with fixes' bob me '' '' --approve
check "yes paren fixes" '**Ready to merge?** Yes (with fixes)' bob me '' '' --approve
check "yes dash fixes" '**Ready to merge?** Yes — with fixes' bob me '' '' --approve
check "no record: a bare yes comments" '**Ready to merge?** Yes' bob me '' '' --comment '**Ready to merge?** Yes' none
check "no record: an explicit approve stays" 'x' bob me approve '' --approve x none
check "final record build fails: a bare yes comments" '**Ready to merge?** Yes' bob me '' '' --comment '**Ready to merge?** Yes' broken
check "final record build fails: an explicit approve stays" 'x' bob me approve '' --approve x broken
check "empty record before posting: a bare yes comments" '**Ready to merge?** Yes' bob me '' '' --comment '**Ready to merge?** Yes' empty
if jq -e '.body | contains("gh-pr-review:round") | not' "$stub/posted.json" >/dev/null; then
	echo "ok   empty record before posting: no marker"
else
	echo "FAIL empty record before posting: a marker was posted"
	fail=1
fi
check "empty record before posting: an explicit approve stays" 'x' bob me approve '' --approve x empty
check "no dash reason" '**Ready to merge?** No — see Critical' bob me '' '' --request-changes

# Only open Critical findings stop an approval: open Important and Minor findings are its follow-ups.
imp='{"schema":1,"round":1,"counts":{"open_blocking":2,"critical":0,"important":2,"minor":3}}'
crit='{"schema":1,"round":1,"counts":{"open_blocking":3,"critical":1,"important":2,"minor":0}}'
y='**Ready to merge?** Yes'
ywf='**Ready to merge?** Yes with fixes'
check "yes, Important open: approve" "$y" bob me '' '' --approve "$y" "$imp"
check "yes with fixes, Important open: approve" "$ywf" bob me '' '' --approve "$ywf" "$imp"
check "yes, a Critical open: comment" "$y" bob me '' '' --comment "$y" "$crit"
check "yes with fixes, a Critical open: comment" "$ywf" bob me '' '' --comment "$ywf" "$crit"
check "no, only Important open: request changes" '**Ready to merge?** No' bob me '' '' --request-changes \
	'**Ready to merge?** No' "$imp"
check "yes, a record without a Critical count and blockers open: comment" "$y" bob me '' '' --comment "$y" \
	'{"schema":1,"round":1,"counts":{"open_blocking":2}}'
check "yes, unknown counts: comment" "$y" bob me '' '' --comment "$y" \
	'{"schema":1,"round":1,"counts":{"open_blocking":null,"critical":null,"important":null,"minor":null}}'
check "yes with fixes, record overridden: comment" "$ywf" bob me '' '' --comment "$ywf" \
	'{"schema":1,"round":1,"ready_overridden":true,"counts":{"open_blocking":1,"critical":1,"important":0}}'
check "explicit approve with a Critical open stays" 'x' bob me approve '' --approve x "$crit"
# The template's alternatives echoed without a choice are no verdict, even with a known zero.
check "unselected alternatives: comment" '**Ready to merge?** Yes | No | Yes with fixes' bob me '' '' --comment
check "unselected alternatives with slashes: comment" '**Ready to merge?** Yes / No / Yes with fixes' bob me '' '' --comment
check "a no whose reason holds a pipe: request changes" '**Ready to merge?** No — the a | b pipeline loses the exit status' \
	bob me '' '' --request-changes
check "unselected qualified alternatives: comment" '**Ready to merge?** Yes (with fixes) | No' bob me '' '' --comment
check "unselected alternatives, escaped pipes: comment" '**Ready to merge?** Yes \| No \| Yes with fixes' bob me '' '' --comment
check "a no, then a word that starts with no: request changes" '**Ready to merge?** No | Not safe on upgrade' bob me '' '' \
	--request-changes
check "unselected alternatives with commas and or: comment" '**Ready to merge?** Yes, No, or Yes with fixes' bob me '' '' \
	--comment
check "unselected alternatives, hyphenated: comment" '**Ready to merge?** Yes-with-fixes / No' bob me '' '' --comment
check "a no whose reason starts with no: request changes" '**Ready to merge?** No | No migration path is provided' \
	bob me '' '' --request-changes
check "unselected alternatives as a question: comment" '**Ready to merge?** Yes / No?' bob me '' '' --comment
check "unselected alternatives with an aside: comment" '**Ready to merge?** Yes / No (or Yes with fixes)' bob me '' '' \
	--comment
check "a no with its reason in parentheses: request changes" '**Ready to merge?** No (see the Critical finding)' \
	bob me '' '' --request-changes
finished=true
exit "$fail"
