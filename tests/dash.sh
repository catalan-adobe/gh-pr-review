#!/usr/bin/env bash
# Runs `gh pr-review dash`: it starts gh-pr-review-dash from PATH (of this checkout's version) with its arguments, and
# the dashboard runs this script for its data. tests/dash-install.sh has the managed binary, installs and updates.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# shellcheck disable=SC2016,SC2034
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
stub=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stub"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

# No managed binary: an empty data folder.
export XDG_DATA_HOME="$stub/data"
unset GH_PR_REVIEW_DASH
# A gh-pr-review-dash of this checkout's version (--version) that prints its arguments and GH_PR_REVIEW_BIN, and exits
# with $DASH_EXIT.
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$root/dash/Cargo.toml" | head -n 1)
mkdir -p "$stub/bin"
cat >"$stub/bin/gh-pr-review-dash" <<S
#!/usr/bin/env bash
[[ "\${1:-}" != --version ]] || { echo "gh-pr-review-dash $version"; exit 0; }
S
cat >>"$stub/bin/gh-pr-review-dash" <<'S'
printf 'args:'
printf ' [%s]' "$@"
printf '\nbin: %s\n' "${GH_PR_REVIEW_BIN-unset}"
exit "${DASH_EXIT:-0}"
S
chmod +x "$stub/bin/gh-pr-review-dash"
# PATH without any gh-pr-review-dash of the caller's.
path=""
IFS=: read -r -a dirs <<<"$PATH"
for d in "${dirs[@]}"; do
	[[ -z "$d" || -x "$d/gh-pr-review-dash" ]] || path="${path:+$path:}$d"
done

run() { # <PATH> args... -> out, err, rc
	local p=$1
	shift
	out=$(PATH="$p" bash "$root/gh-pr-review" "$@" 2>"$stub/err") && rc=0 || rc=$?
	err=$(cat "$stub/err")
}
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n%s\n' "$out" "$err" | sed 's/^/     | /'
		fail=1
	fi
}

unset GH_PR_REVIEW_BIN
run "$stub/bin:$path" dash --ascii --theme "light mode"
expect "dash: runs gh-pr-review-dash with the arguments as given" \
	'[[ $rc == 0 && -z $err && $(sed -n 1p <<<"$out") == "args: [--ascii] [--theme] [light mode]" ]]'
expect "dash: the dashboard runs this script, by its full path" \
	'[[ $(sed -n 2p <<<"$out") == "bin: $root/gh-pr-review" ]]'
ln -s "$root/gh-pr-review" "$stub/gh-pr-review-link"
out=$(PATH="$stub/bin:$path" bash "$stub/gh-pr-review-link" dash 2>&1) && rc=0 || rc=$?
expect "dash: through a link (gh extension install), the script the link names" \
	'[[ $rc == 0 && $(sed -n 2p <<<"$out") == "bin: $root/gh-pr-review" ]]'
GH_PR_REVIEW_BIN="gh pr-review" run "$stub/bin:$path" dash
expect "dash: a GH_PR_REVIEW_BIN of the caller's stays" '[[ $rc == 0 && $(sed -n 2p <<<"$out") == "bin: gh pr-review" ]]'
DASH_EXIT=7 run "$stub/bin:$path" dash
expect "dash: its exit status is the dashboard's" '[[ $rc == 7 ]]'

finished=true
exit "$fail"
