#!/usr/bin/env bash
# Preflight diagnostics and --default-model.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

# A git that ignores GIT_CONFIG_COUNT can't keep the reviewer read-only: --doctor says so, and a run stops before pi.
setup $'**Approach:** Sound' "$clean"
touch "$stub/git.old"
run --doctor
expect "old git: --doctor reports a git that ignores GIT_CONFIG_COUNT" \
	'[[ $rc == 1 && $calls == 0 ]] && grep -q "git ignores GIT_CONFIG_COUNT" "$stub/out.log" && grep -q "2.31" "$stub/out.log"'
run
expect "old git: a run stops before any model call and posts nothing" \
	'[[ $rc == 1 && $calls == 0 && ! -e "$stub/posted.json" ]] && grep -q "git ignores GIT_CONFIG_COUNT" "$stub/out.log"'
rm "$stub/git.old"
run --doctor
expect "old git: --doctor passes the check with a git that reads GIT_CONFIG_COUNT (control)" \
	'[[ $rc == 0 ]] && grep -q "^✓ git reads config from the environment" "$stub/out.log"'
# The fresh fixture's private config folder, never the caller's XDG_CONFIG_HOME.
cfg="$stub/home/.config/gh-pr-review"
run --doctor
expect "doctor: the state folder, no config file, the default clone roots" \
	'grep -qxF "  state folder: $stub/home/.local/state/gh-pr-review" "$stub/out.log" &&
	grep -qxF "  config file: none ($cfg/config.json is optional)" "$stub/out.log" &&
	grep -qxF "  clone roots: ~/repos" "$stub/out.log"'
expect "doctor: gh's login on the PR's host, as gh api reads it with the run's token" \
	'grep -qxF "✓ gh authenticated on github.com as me" "$stub/out.log" &&
		grep -qx "api --hostname github.com user --jq .login " "$stub/gh.calls" &&
		! grep -q "auth status" "$stub/gh.calls"'
expect "doctor: lists the exact Foundry deployment without extensions or inference" \
	'[[ $rc == 0 && $calls == 0 ]] && grep -qxF "✓ pi lists $default (inference not checked)" "$stub/out.log" &&
		grep -qxF -- "--no-context-files --no-skills --no-extensions --no-mcp --no-approve --list-models" "$stub/pi.models.calls"'
cp "$stub/pi.models" "$stub/pi.models.ok"
printf '%s\n' 'provider model context max-out thinking images' 'azure-openai-direct gpt-6.3-astra 1.1M 128K yes yes' \
	'azure-openai gpt-6.3-astra-preview 1.1M 128K yes yes' >"$stub/pi.models"
run --doctor
expect "doctor: a missing Foundry deployment fails with setup advice even when Pi lists near matches" \
	'[[ $rc == 1 && $calls == 0 ]] && grep -qxF "✗ pi did not list $default with extensions disabled" "$stub/out.log" &&
		grep -qF "GH_PR_REVIEW_MODEL" "$stub/out.log" && ! grep -q "All checks passed" "$stub/out.log"'
run --doctor --model github-copilot/gpt-5.6-sol
expect "doctor: a Copilot override checks Copilot credentials instead of listing models" \
	'[[ $rc == 0 && $calls == 0 && ! -e "$stub/pi.models.calls" ]] && grep -qxF "✓ pi has GitHub Copilot credentials" "$stub/out.log"'
mv "$stub/pi.models.ok" "$stub/pi.models"
run --doctor --model "$default:high"
expect "doctor: a thinking suffix does not change the Foundry deployment ID" \
	'[[ $rc == 0 && $calls == 0 ]] && grep -qxF "✓ pi lists $default (inference not checked)" "$stub/out.log"'
unknown_thinking=Azure-OpenAI/gpt-6.3-astra:bogus
run --doctor --model "$unknown_thinking"
expect "doctor: a mixed-case provider is checked and an unrecognized thinking suffix does not match the unsuffixed ID" \
	'[[ $rc == 1 && $calls == 0 ]] && grep -qxF "✗ pi did not list $unknown_thinking with extensions disabled" "$stub/out.log"'
printf '%s\n' 'azure-openai deployment:2026 1.1M 128K yes yes' >>"$stub/pi.models"
run --doctor --model azure-openai/DEPLOYMENT:2026
expect "doctor: a literal model ID containing a colon is matched case-insensitively" \
	'[[ $rc == 0 && $calls == 0 ]] && grep -qxF "✓ pi lists azure-openai/deployment:2026 (inference not checked)" "$stub/out.log"'
mkdir -p "$cfg"
echo '{"roots": ["~/src", "/work"], "clones": {"github.com/o/r": "~/src/r"}}' >"$cfg/config.json"
run --doctor
expect "doctor: the config file and its clone roots" \
	'[[ $rc == 0 ]] && grep -qxF "  config file: $cfg/config.json" "$stub/out.log" &&
	grep -qxF "  clone roots: ~/src, /work" "$stub/out.log"'
echo '{"roots": []}' >"$cfg/config.json"
run --doctor
expect "doctor: roots [] turns the scan off" '[[ $rc == 0 ]] && grep -qxF "  clone roots: none (no scan for clones)" "$stub/out.log"'
echo '{' >"$cfg/config.json"
run --doctor
expect "doctor: an invalid config file fails the check" \
	'[[ $rc == 1 ]] && grep -q "^✗ invalid config file (not one JSON object): $cfg/config.json" "$stub/out.log"'
rm -rf "$cfg"
mkdir -p "$stub/home/.local"
chmod 500 "$stub/home/.local"
run --doctor
chmod 700 "$stub/home/.local"
expect "doctor: a state folder that can't be made, with a note" \
	'[[ $rc == 0 ]] && grep -qxF "  state folder: $stub/home/.local/state/gh-pr-review (note: $stub/home/.local is not writable and searchable, so it can'"'"'t be made)" "$stub/out.log"'
# Writable but not searchable (0600): nothing can be made in it either. Run as run does, without its fresh (which
# would remove the state folder).
doctor_only() {
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" --doctor >"$stub/out.log" 2>&1) && rc=0 || rc=$?
}
rm -rf "$stub/home/.local/state"
mkdir -p "$stub/home/.local/state/gh-pr-review"
chmod 600 "$stub/home/.local/state/gh-pr-review"
doctor_only
chmod 700 "$stub/home/.local/state/gh-pr-review"
expect "doctor alone: gh's login on github.com" \
	'[[ $rc == 0 ]] && grep -qxF "✓ gh authenticated on github.com as me" "$stub/out.log"'
expect "doctor: a state folder that can't be searched, with a note" \
	'[[ $rc == 0 ]] && grep -qxF "  state folder: $stub/home/.local/state/gh-pr-review (note: not writable and searchable, so a review can'"'"'t keep its runs or take its lock)" "$stub/out.log"'
rm -rf "$stub/home/.local/state"
chmod 600 "$stub/home/.local"
doctor_only
chmod 700 "$stub/home/.local"
expect "doctor: a state folder in a folder that can't be searched, with a note" \
	'[[ $rc == 0 ]] && grep -qxF "  state folder: $stub/home/.local/state/gh-pr-review (note: $stub/home/.local is not writable and searchable, so it can'"'"'t be made)" "$stub/out.log"'

# A before-snapshot the run can't save: no baseline to compare with, so no model call.
real_mkdir=$(command -v mkdir)
cat >"$stub/bin/mkdir" <<S
#!/usr/bin/env bash
case "\${*: -1}" in */tripwire/*/before) echo "mkdir: \${*: -1}: Permission denied" >&2; exit 1 ;; esac
exec "$real_mkdir" "\$@"
S
chmod +x "$stub/bin/mkdir"
run
expect "tripwire: a before-snapshot that can't be saved exits 4, with no model call, nothing posted, the session named" \
	'[[ $rc == 4 && $calls == 0 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "could not be saved" "$stub/out.log" && grep -q "Session: $(prdir)/run-" "$stub/out.log"'
rm "$stub/bin/mkdir"
run --help
expect "--help: exit 4 names both causes, a changed checkout and one that could not be read or saved" \
	'[[ $rc == 0 && "$(tr -s " \n" " " <"$stub/out.log")" == *"4 the reviewer changed the review checkout, or it could not be read or its snapshot saved, so a change could not be seen (nothing posted, the session is kept)"* ]]'

# --default-model: the model a run uses without --model, for the dashboard. One line on stdout, and nothing else: no
# gh, git or pi call, no state folder, no check of the prerequisites (a gh that fails changes nothing).
default_model() { # <GH_PR_REVIEW_MODEL, or - for unset> [extra args...]
	local model=$1
	shift
	fresh
	(
		cd "$stub/work" || exit 1
		if [[ $model == - ]]; then unset GH_PR_REVIEW_MODEL; else export GH_PR_REVIEW_MODEL=$model; fi
		HOME="$stub/home" PATH="$stub/bin:$PATH" "$ext_bash" "$root/gh-pr-review" --default-model "$@" \
			>"$stub/out.log" 2>"$stub/err.log"
	) && rc=0 || rc=$?
	collect
}
no_calls() { [[ $calls == 0 && ! -e "$stub/pi.models.calls" && ! -e "$stub/gh.calls" && ! -e "$stub/git.calls" && ! -e "$stub/home/.local/state" ]]; }
cp "$stub/bin/gh" "$stub/gh.real"
printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh.calls"\nexit 1\n' "$stub" >"$stub/bin/gh"
run --doctor
expect "default model: a gh that fails stops --doctor (control)" '[[ $rc == 1 && -s "$stub/gh.calls" ]]'
default_model -
expect "default model: without GH_PR_REVIEW_MODEL, the built-in one, alone on one line, exit 0, with no gh, git or pi call and no state folder" \
	'[[ $rc == 0 && "$(cat "$stub/out.log")" == "$default" && $(wc -l <"$stub/out.log") -eq 1 && ! -s "$stub/err.log" ]] && no_calls'
default_model github-copilot/claude-sonnet-5
expect "default model: GH_PR_REVIEW_MODEL's, as a run takes it" \
	'[[ $rc == 0 && "$(cat "$stub/out.log")" == github-copilot/claude-sonnet-5 && ! -s "$stub/err.log" ]] && no_calls'
default_model ""
expect "default model: an empty GH_PR_REVIEW_MODEL is the built-in one, as a run takes it" \
	'[[ $rc == 0 && "$(cat "$stub/out.log")" == "$default" ]]'
default_model - https://github.com/o/r/pull/1
expect "default model: with anything else it is refused, before any call" \
	'[[ $rc == 1 && ! -s "$stub/out.log" && "$(cat "$stub/err.log")" == "Error: --default-model goes alone: gh pr-review --default-model" ]] && no_calls'
# Anywhere among the CLI's own arguments, before --help, a subcommand or an option that takes a value can have it; not
# after `--`, where the arguments are the program's.
cli() { # args...: gh pr-review with these arguments only, GH_PR_REVIEW_MODEL unset
	fresh
	(
		cd "$stub/work" || exit 1
		unset GH_PR_REVIEW_MODEL
		HOME="$stub/home" PATH="$stub/bin:$PATH" "$ext_bash" "$root/gh-pr-review" "$@" >"$stub/out.log" 2>"$stub/err.log"
	) && rc=0 || rc=$?
	collect
}
refused='Error: --default-model goes alone: gh pr-review --default-model'
for args in "--help --default-model" "--doctor --model --default-model" "status --default-model" \
	"https://github.com/o/r/pull/1 -m --default-model"; do
	# shellcheck disable=SC2086 # the words of $args
	cli $args
	expect "default model: $args is refused, before any call" \
		'[[ $rc == 1 && ! -s "$stub/out.log" && "$(cat "$stub/err.log")" == "$refused" ]] && no_calls'
done
cli --default-model
expect "default model: --default-model alone prints the model (control)" \
	'[[ $rc == 0 && "$(cat "$stub/out.log")" == "$default" && ! -s "$stub/err.log" ]] && no_calls'
cli session https://github.com/o/r/pull/1 -- prog --default-model
expect "default model: after session's --, --default-model is the program's, not refused (control)" \
	'! grep -qF -- "$refused" "$stub/out.log" "$stub/err.log"'
mv "$stub/gh.real" "$stub/bin/gh"
run --help
expect "--help: lists --default-model" 'grep -q "^  --default-model " "$stub/out.log"'
