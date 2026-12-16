#!/usr/bin/env bash
# GitHub accounts, Enterprise host names, and credential scoping.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

setup $'### Approach\n**Approach:** Sound' "$clean"

# What the real git and gh give for <url> (default: the URL the last clone was made from, clone.args) through the -c
# options the run gave that clone (its credential helper, GIT_AUTH): git asks gh auth git-credential, as a fetch does.
# Prints git credential fill's username and password lines (none when no helper answers: no prompt either). Offline:
# gh's only login is the fixture's, a made-up token for ghe.example.com, in a config folder of the test's; with
# <env-token>, GH_ENTERPRISE_TOKEN is that made-up token too, as -u sets it for an Enterprise PR. No setting or token of
# the caller's.
real_git=$(command -v git)
real_gh=$(command -v gh || true)
clone_fill() { # [<url>] [<env-token>]
	local a url="" sub=false next=false opts=() token=()
	# The options before the subcommand, and the argument after --end-of-options.
	while IFS= read -r -d '' a; do
		if [[ $next == true ]]; then
			url=$a
			break
		elif [[ $sub == false && $a == clone ]]; then
			sub=true
		elif [[ $sub == false ]]; then
			opts+=("$a")
		elif [[ $a == --end-of-options ]]; then
			next=true
		fi
	done <"$stub/clone.args"
	url=${1:-$url}
	[[ -n "$url" ]] || return 1
	[[ -z "${2:-}" ]] || token=(GH_ENTERPRISE_TOKEN="$2")
	mkdir -p "$stub/gh-config"
	printf '%s\n' 'ghe.example.com:' '    users:' '        demo:' '            oauth_token: fixture-ghe-token' \
		'    git_protocol: https' '    oauth_token: fixture-ghe-token' '    user: demo' >"$stub/gh-config/hosts.yml"
	printf 'url=%s\n\n' "$url" | env -u GH_HOST -u GIT_ASKPASS -u SSH_ASKPASS -u GIT_CONFIG_PARAMETERS \
		-u GIT_CONFIG_COUNT ${token[@]+"${token[@]}"} HOME="$stub/home" GH_CONFIG_DIR="$stub/gh-config" \
		GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 PATH="$(dirname "$real_gh"):$PATH" \
		"$real_git" ${opts[@]+"${opts[@]}"} credential fill 2>/dev/null | sed -n '/^username=/p; /^password=/p'
}
clone_password() { clone_fill "$@" | sed -n 's/^password=//p'; }

# A GitHub Enterprise PR URL with https's default port, or capitals: every gh call (and the gh command the approach
# prompt suggests) gets the host as gh takes it, as host_key gives it (lowercase, no :443); the link the run prints
# keeps the URL as given. Git clones and fetches from the URL as given but without :443 (git_url_host): git asks gh's
# credential helper for the host as the URL spells it, and gh has no login for GHE.example.com:443. Capitals stay (a
# control): gh finds ghe.example.com's login for GHE.EXAMPLE.COM.
for case in GHE.example.com:443=GHE.example.com GHE.EXAMPLE.COM=GHE.EXAMPLE.COM; do
	host=${case%%=*} git_host=${case#*=}
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" "https://$host/o/r/pull/1" --fresh -y >"$stub/out.log" 2>&1) && rc=0 || rc=$?
	collect
	expect "$host: posted, every gh call on ghe.example.com" \
		'[[ $rc == 0 && $flag == --approve && $(gh_hosts "$stub/gh.calls") == ghe.example.com ]] &&
			grep -qF -- "--repo ghe.example.com/o/r" "$stub/owner-prompt.txt" &&
			grep -qF "Posted → https://$host/o/r/pull/1" "$stub/out.log"'
	expect "$host: git clones and fetches https://$git_host/o/r.git, with gh's credential helper for that host" \
		'[[ $(sed "s/ credential\.https:[^ ]*//g" "$stub/git.calls" | grep -o "https://[^ ]*" | sort -u) == \
			"https://$git_host/o/r.git" ]] &&
			grep -qF "credential.https://$git_host.helper=!gh auth git-credential" "$stub/git.calls" &&
			grep -qF "clone --quiet --depth 50 --end-of-options https://$git_host/o/r.git" "$stub/git.calls" &&
			grep -qF -- "--end-of-options https://$git_host/o/r.git +refs/pull/1/head:" "$stub/git.calls"'
	if [[ -n "$real_gh" ]]; then
		expect "$host: real git and gh, offline: the clone's URL and credential helper get the fixture's login" \
			'[[ $(clone_password) == fixture-ghe-token ]]'
		# The token -u gives the run (GH_ENTERPRISE_TOKEN) goes to the PR's host only. gh auth git-credential answers
		# any host but github.com with it: a mirror that an insteadOf rule of the user's sends the fetch to
		# (url.https://mirror.example/.insteadOf), and which git asks the credential helper about under its own URL,
		# gets nothing from the run's helper, nor a prompt.
		expect "$host: real git and gh, offline: the PR's host gets the run's env token" \
			'[[ $(clone_password "" fixture-env-token) == fixture-env-token ]]'
		expect "$host: real git and gh, offline: a mirror the fetch is sent to gets no login, nor the run's env token" \
			'[[ -z $(clone_fill https://mirror.example/o/r.git fixture-env-token) ]]'
	else
		for what in "the clone's URL and credential helper get the fixture's login" \
			"the PR's host gets the run's env token" \
			"a mirror the fetch is sent to gets no login, nor the run's env token"; do
			echo "skip $host: real git and gh, offline: $what: gh is not installed"
		done
	fi
done

# -u selects a login of the PR URL's host (README): for a github.com PR, a github.com login, looked up there whatever
# host GH_HOST names, and the review is posted with its token.
GH_HOST=GHE.example.com:443 run -u alice
expect "-u alice with GH_HOST=GHE.example.com:443: posted with the github.com login's token" \
	'[[ $rc == 0 && $flag == --approve && $(cat "$stub/post.token") == token-alice ]] &&
		grep -qx "auth token --hostname github.com --user alice " "$stub/gh.calls"'

# A GitHub Enterprise PR, given with https's default port: alice's login there, whatever host GH_HOST names, and every
# gh call of the run (the PR reads, the history, the login, the post) has its token, the one gh reads for that host.
# The login gh has on github.com is not asked for.
run_url() { # <PR URL> extra args...: run, for that PR
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" "$1" --fresh -y "${@:2}" >"$stub/out.log" 2>&1) && rc=0 || rc=$?
	collect
}
# The preflight reads the account's login there, with the token the run uses, and the round history's check uses that
# login: one read.
GH_HOST=github.com run_url https://GHE.example.com:443/o/r/pull/1 -u alice
expect "-u alice, a PR on GHE.example.com:443: posted, every gh call with alice's ghe.example.com token" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|token-alice-ghe" ]] &&
		! grep -q "auth status" "$stub/gh.calls" &&
		grep -q "^ghe.example.com|token-alice-ghe|api --hostname ghe.example.com --method POST " "$stub/gh.hosts" &&
		[[ $(grep -c "^ghe.example.com|token-alice-ghe|api --hostname ghe.example.com user " "$stub/gh.hosts") == \
			1 ]] &&
		[[ $(grep -c "|auth token " "$stub/gh.hosts") == 1 ]] &&
		grep -qx "auth token --hostname ghe.example.com --user alice " "$stub/gh.calls"'
fresh
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" https://GHE.example.com:443/o/r/pull/1 --check --json -u alice \
	>"$stub/check.json" 2>"$stub/out.log") && rc=0 || rc=$?
collect
expect "--check --json -u alice, a PR on GHE.example.com:443: the decision, every gh call with alice's GHE token" \
	'[[ $rc == 0 && $calls == 0 && $(jq -r .decision "$stub/check.json") == run &&
		$(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|token-alice-ghe" ]] &&
		grep -qx "auth token --hostname ghe.example.com --user alice " "$stub/gh.calls"'
# A GHE.com PR: gh reads GH_TOKEN for it, as for github.com. The preflight's check of gh's login is of the PR's host:
# github.com's, with alice's acme.ghe.com token, would fail.
run_url https://acme.ghe.com/o/r/pull/1 -u alice
expect "-u alice, a PR on acme.ghe.com: posted, every gh call with alice's acme.ghe.com token, the preflight's too" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "acme.ghe.com|token-alice-acme" ]] &&
		[[ $(head -2 "$stub/gh.calls" | tail -1) == "api --hostname acme.ghe.com user --jq .login " ]]'
# Git never gets the token -u gives the run in its environment (GH_TOKEN and GITHUB_TOKEN too, for a GHE.com host),
# nor any password prompt: the caller's askpass adapter (GIT_ASKPASS) would give GITHUB_TOKEN to any host, a mirror
# that an insteadOf rule of the user's sends the fetch to (and which git asks for a login under its own URL), and Git
# LFS fetches a checkout's files with the helpers of the user's own config. Every git command, the checkout's
# included, runs without the four token variables, the checkout with the run's credential helper; the PR's host
# still gets alice's token, from the run's helper. Offline, with real git and gh: their only token is alice's
# made-up one.
cat >"$stub/askpass" <<S
#!/usr/bin/env bash
printf '%s\n' "\$1" >>"$stub/askpass.calls"
printf '%s\n' "\${GITHUB_TOKEN:-}"
S
chmod +x "$stub/askpass"
rm -f "$stub/askpass.calls" "$stub/fill.mirror" "$stub/fill.host"
if [[ -n "$real_gh" ]]; then
	mkdir -p "$stub/gh-empty"
	printf '%s\n' "$real_git" >"$stub/real-git"
	dirname "$real_gh" >"$stub/real-gh-dir"
	touch "$stub/git.fill"
fi
GIT_ASKPASS="$stub/askpass" run_url https://acme.ghe.com/o/r/pull/1 -u alice
rm -f "$stub/git.fill"
expect "-u alice, a PR on acme.ghe.com: no git command gets a GitHub token in its environment, the checkout neither" \
	'[[ $rc == 0 ]] && grep -q "^|.* checkout --quiet --detach " "$stub/git.env" && ! grep -qv "^|" "$stub/git.env"'
expect "-u alice, a PR on acme.ghe.com: the checkout runs with the run's credential helper only" \
	'grep -q "credential.helper= -c credential.https://acme.ghe.com.helper= .* checkout --quiet --detach " \
		"$stub/git.calls"'
if [[ -n "$real_gh" ]]; then
	expect "-u alice, a PR on acme.ghe.com, real git and gh, offline: a mirror gets no token, askpass is not asked" \
		'[[ -f "$stub/fill.mirror" && ! -s "$stub/fill.mirror" && ! -e "$stub/askpass.calls" ]]'
	expect "-u alice, a PR on acme.ghe.com, real git and gh, offline: the helper gives the PR's host alice's token" \
		'[[ $(cat "$stub/fill.host") == token-alice-acme ]]'
else
	for what in "a mirror gets no token, askpass is not asked" "the helper gives the PR's host alice's token"; do
		echo "skip -u alice, a PR on acme.ghe.com, real git and gh, offline: $what: gh is not installed"
	done
fi
# The preflight's check fails on the PR's host (a token gh reads for it that the host refuses): exit 1, the host
# named, before any other gh call.
GH_ENTERPRISE_TOKEN=refused run_url https://ghe.example.com/o/r/pull/1
expect "gh's login refused on the PR's host: exit 1 at the preflight, the host named" \
	'[[ $rc == 1 && $calls == 0 && $(paste -sd"|" "$stub/gh.calls") == \
		"config get --host ghe.example.com user |api --hostname ghe.example.com user --jq .login " ]] &&
		grep -qF "gh not authenticated on ghe.example.com" "$stub/out.log" &&
		grep -qF "gh auth login --hostname ghe.example.com" "$stub/out.log"'
# The preflight checks the credential the run uses on the PR's host, not every login gh stores there: alice's valid
# token passes, though bob's stored token on that host has expired.
echo ghe.example.com >"$stub/gh.stale"
run_url https://ghe.example.com/o/r/pull/1 -u alice
rm "$stub/gh.stale"
expect "-u alice, a PR on ghe.example.com where bob's stored token has expired: posted with alice's token" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|token-alice-ghe" ]]'
# An Enterprise token in the environment goes to a host bound to it apart from the PR's URL only: the host GH_HOST
# names, or one gh stores a login for. gh would send it to whatever host --hostname names: for a PR on another host,
# the run stops at the preflight, before any gh call to that host, and says how to bind it. gh's config is read with
# gh config get, which sends no request.
echo github.com >"$stub/gh.stored"
GH_ENTERPRISE_TOKEN=token-env-ghe GH_HOST=ghe.example.com run_url https://other.example/o/r/pull/1
expect "an env token, GH_HOST=ghe.example.com, a PR on other.example: exit 1, no gh call to other.example" \
	'[[ $rc == 1 && $calls == 0 && ! -e "$stub/clone.args" ]] && ! grep -qs "^other.example|" "$stub/gh.hosts" &&
		[[ $(paste -sd"|" "$stub/gh.calls") == "config get --host other.example user " ]] &&
		grep -qF "gh has no login for other.example" "$stub/out.log" &&
		grep -qF "gh auth login --hostname other.example (or set GH_HOST=other.example" "$stub/out.log"'
GH_ENTERPRISE_TOKEN=token-env-ghe run_url https://ghe.example.com/o/r/pull/1
expect "an env token for ghe.example.com, no stored login there, no GH_HOST: exit 1, no gh call to that host" \
	'[[ $rc == 1 && $calls == 0 && $(cat "$stub/gh.calls") == "config get --host ghe.example.com user " ]] &&
		grep -qF "gh has no login for ghe.example.com" "$stub/out.log"'
GH_ENTERPRISE_TOKEN=token-env-ghe GH_HOST=GHE.example.com:443 run_url https://ghe.example.com/o/r/pull/1
expect "an env token, GH_HOST=GHE.example.com:443, a PR on ghe.example.com: posted with that token" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|token-env-ghe" ]]'
GH_ENTERPRISE_TOKEN=token-env-ghe GH_HOST=ghe.local run_url https://ghe.example.com/o/r/pull/1 -u alice
expect "an env token, GH_HOST=ghe.local, -u alice, a PR on ghe.example.com: posted with alice's token" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|token-alice-ghe" ]] &&
		! grep -q "^config get " "$stub/gh.calls"'
printf '%s\n' github.com ghe.example.com >"$stub/gh.stored"
GH_HOST=ghe.local run_url https://ghe.example.com/o/r/pull/1
expect "a login gh stores for ghe.example.com, GH_HOST=ghe.local, a PR on ghe.example.com: posted with that login" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "ghe.example.com|-" ]]'
echo github.com >"$stub/gh.stored"
# No login gh stores on that host, and no token: exit 1 at the preflight, the host named.
run_url https://ghe.example.com/o/r/pull/1
rm "$stub/gh.stored"
expect "no login on ghe.example.com: exit 1 at the preflight, the host named" \
	'[[ $rc == 1 && $calls == 0 && $(cat "$stub/gh.calls") == "config get --host ghe.example.com user " ]] &&
		grep -qF "gh has no login for ghe.example.com" "$stub/out.log" &&
		grep -qF "gh auth login --hostname ghe.example.com" "$stub/out.log"'
# A github.com PR (a control): alice's github.com login, and its token on every call.
GH_HOST=GHE.example.com:443 run_url https://github.com/o/r/pull/1 -u alice
expect "-u alice, a github.com PR: posted, every gh call with alice's github.com token" \
	'[[ $rc == 0 && $flag == --approve && $(gh_host_tokens "$stub/gh.hosts") == "github.com|token-alice" ]] &&
		grep -qx "auth token --hostname github.com --user alice " "$stub/gh.calls"'
# A login gh has on github.com only: for a PR on GHE.example.com:443 the run stops before any other gh call, clone or
# model call, and says on which host the login is missing.
run_url https://GHE.example.com:443/o/r/pull/1 -u ci
expect "-u ci, a PR on GHE.example.com:443, where ci has no login: exit 1, the host named, nothing else run" \
	'[[ $rc == 1 && $calls == 0 && ! -e "$stub/posted.json" && ! -e "$stub/git.calls" ]] &&
		grep -qF "no gh login for '"'"'ci'"'"' on ghe.example.com" "$stub/out.log" &&
		[[ $(grep -vc "^auth token " "$stub/gh.calls") == 0 ]]'
