#!/usr/bin/env bash
# Runs the whole gh-pr-review script with stub git, gh and pi, and checks the orchestration:
# how many model calls run, what the code review gets, and what is posted.
# Conditions are single-quoted on purpose: expect() evals them after each run sets rc, calls, body and flag.
# GH_PR_REVIEW_TEST_BASH: the bash that runs the extension (default: bash from PATH): a command name, or a path,
# relative to the folder the tests start in, e.g. GH_PR_REVIEW_TEST_BASH=/bin/bash bash tests/flow.sh runs it under
# macOS bash 3.2.
# shellcheck disable=SC2016,SC2034,SC2329 # SC2329: helpers such as no_session run inside expect's eval
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# The caller's credentials never reach the stubs, nor a real gh by mistake.
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
ext_bash=${GH_PR_REVIEW_TEST_BASH:-bash}
# A relative path is the launch folder's: each run changes folder before it starts the extension.
[[ "$ext_bash" != */* || "$ext_bash" == /* ]] || ext_bash="$PWD/$ext_bash"
# Every setup's stub folder is in one folder, removed on exit.
stubs=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$stubs"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
# The state folder is $stub/home/.local/state/gh-pr-review (HOME is $stub/home in every run): never the real one.
unset XDG_STATE_HOME XDG_CONFIG_HOME GH_PR_REVIEW_STATE
unset GH_PR_REVIEW_MODEL
default=azure-openai/gpt-6.3-astra

# What gh 2.97 itself refuses before any request, for the stub gh to refuse it too: a --hostname with a port, https's
# default one included ("error parsing `--hostname`: invalid hostname"). It takes capitals, and a --repo host with a
# port (it drops the port).
gh_refuses='prev=""
for a in "$@"; do
	[[ "$prev" != --hostname || "$a" != *:* ]] || { echo "error parsing \`--hostname\`: invalid hostname" >&2; exit 1; }
	prev=$a
done'
# The hosts the gh calls in <log> name, with --hostname or in --repo, one line, without repeats.
gh_hosts() { # <log>
	sed -nE 's/.*--hostname ([^ ]+).*/\1/p; s/.*--repo ([^/ ]+)\/.*/\1/p' "$1" | sort -u | paste -sd' ' -
}

# gh auth token as gh 2.97 answers it: the login is looked up on --hostname, else on the host GH_HOST names, else on
# github.com. The logins: alice on github.com, on ghe.example.com, on ghe.local and on acme.ghe.com (a token each), ci
# on github.com only.
gh_auth_token='h=${GH_HOST:-github.com} u=""
while [[ $# -gt 0 ]]; do
	case "$1" in --hostname) h=$2 ;; --user) u=$2 ;; esac
	shift
done
case "$u@$h" in
alice@github.com) echo token-alice ;;
alice@ghe.example.com) echo token-alice-ghe ;;
alice@ghe.local) echo token-alice-ghe-local ;;
alice@acme.ghe.com) echo token-alice-acme ;;
ci@github.com) echo token-ci ;;
*) echo "no oauth token found for $h account $u" >&2; exit 1 ;;
esac'
# The host a gh call goes to (--hostname, or gh auth status's -h, else the host of --repo, else GH_HOST, else
# github.com) and the token gh reads for it: GH_TOKEN, else GITHUB_TOKEN, for github.com and a GHE.com host
# (*.ghe.com); GH_ENTERPRISE_TOKEN, else GITHUB_ENTERPRISE_TOKEN, for another host ("-": none, the stored login).
gh_host_token='h=${GH_HOST:-github.com} prev=""
for a in "$@"; do
	case "$prev" in --hostname | -h) h=$a ;; --repo) h=${a%%/*} ;; esac
	prev=$a
done
case "$h" in
github.com | *.ghe.com) t=${GH_TOKEN:-${GITHUB_TOKEN:--}} ;;
*) t=${GH_ENTERPRISE_TOKEN:-${GITHUB_ENTERPRISE_TOKEN:--}} ;;
esac'
# The gh calls in <log> (gh.hosts) to GitHub, each as <host>|<token> (gh_host_token), one line, without repeats: not gh
# auth token's, which reads gh's own store.
gh_host_tokens() { # <log>
	grep -v '^[^|]*|[^|]*|auth token ' "$1" | cut -d'|' -f1,2 | sort -u | paste -sd' ' -
}

setup() { # approach-output code-review-output [discussion-exit-code] [failing-pass: owner|code]
	stub=$(mktemp -d "$stubs/stub.XXXXXX")
	mkdir -p "$stub/bin" "$stub/home/.pi/agent" "$stub/work"
	: >"$stub/pi.calls"
	printf '%s\n' 'provider model context max-out thinking images' 'azure-openai gpt-6.3-astra 1.1M 128K yes yes' \
		>"$stub/pi.models"
	echo '{"github-copilot":{}}' >"$stub/home/.pi/agent/auth.json"
	printf '%s' "$1" >"$stub/approach.out"
	printf '%s' "$2" >"$stub/review.out"
	echo '{"comments":[],"reviews":[]}' >"$stub/discussion.json"
	echo '[]' >"$stub/rest-reviews.json"
	echo '[]' >"$stub/rest-comments.json"
	rm -f "$stub/git.base" "$stub/git.missing" "$stub/git.rebased" "$stub/git.retargeted" "$stub/git.diff-fails" "$stub/git.far-base" "$stub/git.deepened" "$stub/git.old"
	# The PR head the Nth "pr view" returns: line N of heads, or its last line. The clone checks out line 1.
	echo head1 >"$stub/heads"
	cat >"$stub/bin/gh" <<S
#!/usr/bin/env bash
printf '%s\n' "\$(tr '\n' ' ' <<<"\$*")" >>"$stub/gh.calls"
# gh config get reads gh's own config, with no request: the login gh stores for a host (gh.stored: the hosts it stores
# one for, default all). Not in gh.hosts, the calls to a host.
if [[ "\$1 \$2 \$3 \$5" == "config get --host user" ]]; then
	[[ ! -f "$stub/gh.stored" ]] || grep -qx "\$4" "$stub/gh.stored" || {
		echo 'could not find key "user"' >&2
		exit 1
	}
	echo me
	exit 0
fi
$gh_host_token
printf '%s|%s|%s\n' "\$h" "\$t" "\$(tr '\n' ' ' <<<"\$*")" >>"$stub/gh.hosts"
$gh_refuses
case "\$*" in
# The follow-up issue: issues.json, the open issues (default none), listed by their creator as GitHub does; issue.json,
# the one a GET by number reads (#77, absent: 404; issue.get.fail: a 502); a new one is #77 (its request in
# issue.created.json, issue.post.fail: GitHub refuses it), an edit is kept in issue.patched.json.
*"--method POST repos/o/r/issues --input"*)
	cat >"$stub/issue.created.json"
	[[ -f "$stub/issue.post.fail" ]] && exit 1
	echo '{"number":77,"html_url":"https://github.com/o/r/issues/77"}' ;;
*"--method PATCH repos/o/r/issues/"*) cat >"$stub/issue.patched.json" ;;
*"repos/o/r/issues?state=open"*)
	creator=\$(sed -n 's/.*creator=\([^&]*\).*/\1/p' <<<"\$*")
	jq -c --arg c "\$creator" '[.[] | select(\$c == "" or .user.login == \$c)]' "$stub/issues.json" 2>/dev/null || echo '[]' ;;
*"repos/o/r/issues/77")
	[[ ! -f "$stub/issue.get.fail" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
	cat "$stub/issue.json" 2>/dev/null || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; } ;;
*"--method POST"*pulls/1/reviews*)
	echo "\${GH_TOKEN:-}" >"$stub/post.token"
	[[ -f "$stub/post.fail" ]] && exit 1
	while [[ \$# -gt 0 ]]; do [[ "\$1" == --input ]] && cp "\$2" "$stub/posted.json"; shift; done
	# post.lost: the request fails, and the reviews change as this jq program says (\$p[0]: the request; lost_as).
	if [[ -f "$stub/post.lost" ]]; then
		jq --slurpfile p "$stub/posted.json" -f "$stub/post.lost" "$stub/rest-reviews.json" >"$stub/rest-reviews.tmp"
		mv "$stub/rest-reviews.tmp" "$stub/rest-reviews.json"
		exit 1
	fi ;;
*pulls/1/reviews*)
	# reviews.fail: how many reads of the reviews fail from now on.
	n=\$(cat "$stub/reviews.fail" 2>/dev/null || echo 0)
	[[ "\$n" -gt 0 ]] && { echo "\$((n - 1))" >"$stub/reviews.fail"; exit 1; }
	# Reviews by members unless a fixture says otherwise.
	jq 'map(.author_association //= "MEMBER")' "$stub/rest-reviews.json" ;;
*issues/1/comments*) cat "$stub/rest-comments.json" ;;
*pulls/1/comments*) echo '[]' ;;
*"auth status"*)
	# gh auth status checks the host's accounts, as gh stores them: on a host it stores no login for (gh.stored: the
	# hosts it does, default all), it fails unless GH_HOST names that host, whatever token the environment gives it;
	# with an expired stored token on the host (gh.stale: those hosts, bob's), it fails too, whichever account the
	# run uses. Then it checks the token it reads for the host with that host: the stored login's (-) passes, another
	# host's fails.
	if [[ -f "$stub/gh.stored" ]] && ! grep -qx "\$h" "$stub/gh.stored" && [[ "\${GH_HOST:-}" != "\$h" ]]; then
		echo "You are not logged into any accounts on \$h" >&2
		exit 1
	fi
	grep -qx "\$h" "$stub/gh.stale" 2>/dev/null && { echo "X Failed to log in to \$h account bob" >&2; exit 1; }
	case "\$t@\$h" in
	-@* | token-alice@github.com | token-ci@github.com | token-alice-ghe@ghe.example.com | \
		token-alice-ghe-local@ghe.local | token-alice-acme@acme.ghe.com | token-env-ghe@ghe.example.com) exit 0 ;;
	*) echo "X Failed to log in to \$h using token" >&2; exit 1 ;;
	esac ;;
"auth token "*)
	$gh_auth_token ;;
*"api"*user*)
	# user.fail: how many reads of this account's login fail from now on.
	n=\$(cat "$stub/user.fail" 2>/dev/null || echo 0)
	[[ "\$n" -gt 0 ]] && { echo "\$((n - 1))" >"$stub/user.fail"; exit 1; }
	# The host checks the token gh reads for it, and only that one: the stored login's (-) passes on a host gh stores
	# one for (gh.stored), another host's token fails.
	case "\$t@\$h" in
	-@*) [[ ! -f "$stub/gh.stored" ]] || grep -qx "\$h" "$stub/gh.stored" || {
		echo "To get started with GitHub CLI, please run:  gh auth login" >&2
		exit 4
	} ;;
	token-alice@github.com | token-ci@github.com | token-alice-ghe@ghe.example.com | \
		token-alice-ghe-local@ghe.local | token-alice-acme@acme.ghe.com | token-env-ghe@ghe.example.com) ;;
	*) echo "HTTP 401: Bad credentials (https://\$h/api/v3/user)" >&2; exit 1 ;;
	esac
	echo me ;;
*graphql*) echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}' ;;
*"--json comments,reviews"*) [[ "${3:-0}" == 0 ]] || exit ${3:-0}; cat "$stub/discussion.json" ;;
*"pr view"*)
	# record.vanish: the preview round.json, once written, is emptied (the head check right before the post).
	if [[ -f "$stub/record.vanish" ]]; then
		for f in "$stub"/home/.local/state/gh-pr-review/github.com/o/r/1/run-*/round.json; do [[ -f "\$f" ]] && : >"\$f"; done
	fi
	n=\$((\$(cat "$stub/heads.n" 2>/dev/null || echo 0) + 1))
	echo "\$n" >"$stub/heads.n"
	head=\$(sed -n "\${n}p" "$stub/heads")
	[[ -n "\$head" ]] || head=\$(tail -1 "$stub/heads")
	# head-ref: the PR's head branch, "h" unless it says otherwise.
	ref=\$(cat "$stub/head-ref" 2>/dev/null || echo h)
	echo '{"title":"T","body":"B","headRefName":"'"\$ref"'","baseRefName":"main","author":{"login":"bob"},"additions":1,"deletions":0,"changedFiles":1,"headRefOid":"'"\$head"'"}' ;;
esac
S
	# git: HEAD is the first line of heads (the PR head the clone checks out) and the merge-base bbbb (or the SHA in
	# git.base). Any other SHA resolves to itself, unless listed in git.missing. The previous head is an ancestor of the head unless git.rebased exists, and the previous base one of the base unless
	# git.retargeted exists. git.diff-fails makes `git diff` fail.
	# git.far-base: no merge-base until a `fetch --deepen` (logged in git.deepened); "never": not even then.
	# git.old: a git older than 2.31, which ignores the config in GIT_CONFIG_COUNT.
	# git.env: each call's GitHub token variables (their names, none when git gets none), then | and its arguments.
	# git.fill: a clone asks the real git (real-git) and gh (in real-gh-dir, with the empty config in gh-empty) for a
	# login, as a fetch does, with the clone's options and its environment: for a mirror's URL (fill.mirror) and the
	# clone's (fill.host), the password, if any.
	cat >"$stub/bin/git" <<'S'
#!/usr/bin/env bash
s=$(cd "$(dirname "$0")/.." && pwd)
printf '%s\n' "$*" >>"$s/git.calls"
vars=""
for v in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN; do [[ -z ${!v+x} ]] || vars+=" $v"; done
printf '%s|%s\n' "${vars# }" "$*" >>"$s/git.env"
if [[ -f "$s/git.fill" && " $* " == *" clone "* ]]; then
	opts=()
	for a in "$@"; do
		[[ "$a" == clone ]] && break
		opts+=("$a")
	done
	fill() { # <url>
		printf 'url=%s\n\n' "$1" | GH_CONFIG_DIR="$s/gh-empty" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
			PATH="$(cat "$s/real-gh-dir"):$PATH" "$(cat "$s/real-git")" "${opts[@]}" credential fill 2>/dev/null |
			sed -n 's/^password=//p'
	}
	fill https://mirror.example/o/r.git >"$s/fill.mirror"
	fill "${@: -2:1}" >"$s/fill.host"
fi
H=$(head -1 "$s/heads" 2>/dev/null || echo aaaa) B=$(cat "$s/git.base" 2>/dev/null || echo bbbb)
# A clone's arguments, one per NUL-terminated field, in clone.args: the -c options the run gives git, and its URL.
for a in "$@"; do [[ "$a" == clone ]] && mkdir -p "${@: -1}" && printf '%s\0' "$@" >"$s/clone.args"; done
case "$*" in
*"config --get gh-pr-review.probe") [[ -f "$s/git.old" || ${GIT_CONFIG_KEY_0:-} != gh-pr-review.probe ]] || echo "${GIT_CONFIG_VALUE_0:-}" ;;
*"rev-parse --is-shallow-repository"*) echo false ;;
*"rev-parse --verify"*)
	sha=${*: -1}
	sha=${sha%^\{commit\}}
	if grep -qx -- "$sha" "$s/git.missing" 2>/dev/null; then exit 1; fi
	[[ $sha == HEAD ]] && sha=$H
	echo "$sha"
	;;
*rev-parse*) echo "$H" ;;
*"fetch "*--deepen*) printf '%s\n' "$*" >>"$s/git.deepened" ;;
*"merge-base --is-ancestor"*" $H") [[ ! -f "$s/git.rebased" ]] ;;
*"merge-base --is-ancestor"*" $B") [[ ! -f "$s/git.retargeted" ]] ;;
*"merge-base --is-ancestor"*) true ;;
*merge-base*)
	if [[ -f "$s/git.far-base" ]] && { [[ ! -f "$s/git.deepened" ]] || grep -qx never "$s/git.far-base"; }; then exit 1; fi
	echo "$B"
	;;
*"diff --name-only"*)
	[[ ! -f "$s/git.diff-fails" ]] || exit 1
	printf 'd.js\0'
	;;
esac
S
	cat >"$stub/bin/pi" <<S
#!/usr/bin/env bash
if [[ "\${*: -1}" == --list-models ]]; then
	printf '%s\n' "\$*" >>"$stub/pi.models.calls"
	cat "$stub/pi.models"
	exit
fi
echo call >>"$stub/pi.calls"
pwd >"$stub/pi.pwd"
# pi.evil: each pass logs its folder and tries git stash (refused); the code review then tries git checkout -b evil
# (refused) and runs the real git with the arguments in pi.evil (the tripwire's case).
if [[ -f "$stub/pi.evil" ]]; then
	echo "pwd: \$(pwd)" >>"$stub/pi.git"
	git stash >>"$stub/pi.git" 2>&1 || true
	if [[ "\${*: -1}" != *"long-time maintainer"* ]]; then
		git checkout -b evil >>"$stub/pi.git" 2>&1 || true
		read -ra evil <"$stub/pi.evil"
		"\$GH_PR_REVIEW_REAL_GIT" -C . "\${evil[@]}" >>"$stub/pi.git" 2>&1
	fi
fi
# pi.script: a bash script the code review runs in its folder, with pi's environment (the real git is
# \$GH_PR_REVIEW_REAL_GIT).
if [[ -f "$stub/pi.script" && "\${*: -1}" != *"long-time maintainer"* ]]; then
	bash "$stub/pi.script" >>"$stub/pi.git" 2>&1
fi
if [[ "\${*: -1}" == *"long-time maintainer"* ]]; then [[ "${4:-}" == owner ]] && exit 7
	printf '%s' "\${*: -1}" >"$stub/owner-prompt.txt"; cat "$stub/approach.out"; else
	[[ "${4:-}" == code ]] && exit 7
	# A round someone else posts while this review runs.
	[[ -f "$stub/reviews.after" ]] && cp "$stub/reviews.after" "$stub/rest-reviews.json"
	# GitHub failing the reads of the history from now on.
	[[ -f "$stub/reviews.fail.after" ]] && cp "$stub/reviews.fail.after" "$stub/reviews.fail"
	# The stub jq breaking from now on (bash keeps the path of a command it ran: the stub is there from the start).
	[[ -f "$stub/jq.fail.after" ]] && touch "$stub/jq.fail"
	printf '%s\n' "\${@:1:\$#-1}" >"$stub/code-flags.txt"
	printf '%s' "\${*: -1}" >"$stub/code-prompt.txt"; cat "$stub/review.out"; fi
S
	chmod +x "$stub/bin/"*
}

# Every run is --fresh, a clone in the run folder, so the stub git stays simple; run_local reviews in a local clone.
run() { # extra args... (always -y; run_no_y for the interactive path, with no terminal on stdin)
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --fresh -y "$@" >"$stub/out.log" 2>&1) && rc=0 || rc=$?
	collect
}

run_no_y() { # no extra args: the interactive path, with no terminal on stdin
	fresh
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --fresh </dev/null >"$stub/out.log" 2>&1) && rc=0 || rc=$?
	collect
}

# Runs a command on a pseudo-terminal: util-linux or BSD script.
in_tty() { # command...
	local cmd
	printf -v cmd '%q ' "$@"
	if script --version >/dev/null 2>&1; then script -qec "$cmd" /dev/null; else script -q /dev/null "$@"; fi
}

# Types each answer once its prompt shows in the log (10 s at most each), then holds the terminal's input open until
# the run is done, so script never sends an end of file the run could read as an answer.
answer() { # log done-file prompt answer [prompt answer]...
	local log="$1" done="$2" i
	shift 2
	while [[ $# -ge 2 ]]; do
		for ((i = 0; i < 100; i++)); do
			grep -qF -- "$1" "$log" 2>/dev/null && break
			sleep 0.1
		done
		printf '%s\n' "$2"
		shift 2
	done
	for ((i = 0; i < 600; i++)); do
		[[ -f "$done" ]] && return 0
		sleep 0.1
	done
}

run_tty() { # prompt answer [prompt answer]...: the interactive path, on a terminal, without -y
	fresh
	: >"$stub/out.log"
	rm -f "$stub/tty.done"
	answer "$stub/out.log" "$stub/tty.done" "$@" | (
		cd "$stub/work" || exit 1
		code=0
		HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
			in_tty "$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --fresh >"$stub/out.log" 2>&1 || code=$?
		touch "$stub/tty.done"
		exit "$code"
	) && rc=0 || rc=$?
	collect
}

fresh() { # each run starts with no model calls, nothing posted and no session
	: >"$stub/pi.calls"
	rm -rf "$stub/posted.json" "$stub/heads.n" "$stub/home/.local/state" "$stub/gh.calls" "$stub/gh.hosts" \
		"$stub/git.calls" "$stub/git.env" "$stub/clone.args" "$stub/post.token" "$stub/pi.models.calls"
	# lock.pid: a run of this PR holds the lock with that PID.
	if [[ -f "$stub/lock.pid" ]]; then
		mkdir -p "$(prdir)/lock"
		cp "$stub/lock.pid" "$(prdir)/lock/pid"
	fi
}

# The PR's state folder, and its run folders.
prdir() { echo "$stub/home/.local/state/gh-pr-review/github.com/o/r/1"; }
runs() { (cd "$(prdir)" 2>/dev/null && ls -d run-* round-* preview-* 2>/dev/null) | paste -sd' ' -; }
no_session() { [[ -z $(runs) && ! -e "$stub/work/pr-review-sessions" ]]; }
# shellcheck disable=SC2012 # the mode column only
mode() { ls -ld "$1" | cut -c1-10; }

collect() {
	calls=$(wc -l <"$stub/pi.calls" | tr -d ' ')
	# What the review API got: the body, the event as the old gh pr review flag, and the commit it is bound to.
	body=$(jq -r '.body' "$stub/posted.json" 2>/dev/null || true)
	flag=$(jq -r '{APPROVE: "--approve", COMMENT: "--comment", REQUEST_CHANGES: "--request-changes"}[.event] // "?"' \
		"$stub/posted.json" 2>/dev/null || true)
	commit=$(jq -r '.commit_id' "$stub/posted.json" 2>/dev/null || true)
	record=$(cat "$(prdir)"/*/round.json 2>/dev/null || true)
}

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2): rc=$rc calls=$calls flag=$flag"
		tail -5 "$stub/out.log"
		fail=1
	fi
}

# A clean code review: a severity section that says none, so its blockers are known (0) and a bare yes approves.
clean=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n*(none found)*\n\n### Assessment\n**Ready to merge?** Yes'
setup $'### Approach\n**Approach:** Sound' "$clean"
run
expect "sound: two model calls" '[[ $calls == 2 ]]'
expect "sound: code prompt gets the approach notes" 'grep -q "Maintainer.s approach notes" "$stub/code-prompt.txt"'
expect "sound: code prompt points to the discussion" 'grep -q "context/pr-discussion.md" "$stub/code-prompt.txt"'
expect "sound: code prompt says not to re-raise settled points" 'grep -q "new evidence" "$stub/code-prompt.txt"'
expect "sound: posts approach then review" '[[ $body == *"**Approach:** Sound"*"**Ready to merge?** Yes"* ]]'
expect "sound: approves on bare yes" '[[ $flag == --approve ]]'
expect "sound: a review without a model override passes the default to pi" \
	'[[ $(sed -n "3p" "$stub/code-flags.txt") == "$default" ]]'
expect "sound: the reviewer's pi flags: its tools approved, not the shepherd's --no-tools" \
	'[[ $(tr "\n" " " <"$stub/code-flags.txt") == "--print --model "*" --no-context-files --no-skills --no-extensions --approve --thinking high --name pr-review #1 o/r " ]]'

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

setup $'### Approach\n**Approach:** Rethink — use lib/http' 'never used'
run
expect "rethink: one model call" '[[ $calls == 1 ]]'
expect "rethink: posts the approach only" '[[ $body == *"**Approach:** Rethink"* && $body != *"never used"* ]]'
expect "rethink: requests changes" '[[ $flag == --request-changes ]]'

setup $'### Approach\n**Approach:** Rethink\n\nApproach notes: use the shared client.' 'never used'
run
expect "rethink then prose: still one model call" '[[ $calls == 1 ]]'
expect "rethink then prose: requests changes" '[[ $flag == --request-changes ]]'

setup 'no verdict here' $'**Ready to merge?** Yes, with fixes'
run
expect "missing verdict: code review still runs" '[[ $calls == 2 ]]'
expect "qualified yes: comment, not approve" '[[ $flag == --comment ]]'

# A code review of only whitespace is a failed run: nothing posted.
setup $'**Approach:** Sound' $'  \n\t\n   '
run
expect "empty code review: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "the code review came back empty" "$stub/out.log"'
expect "empty code review: names the session" 'grep -q "gh-pr-review/github.com/o/r/1/run-" "$stub/out.log"'

# A NUL byte is not whitespace to grep, but bash drops it when it loads the review: what is posted is empty.
# Written to review.out directly, since a bash argument cannot carry a NUL.
setup $'**Approach:** Sound' ''
printf '\0\n' >"$stub/review.out"
run
expect "a code review of a NUL byte: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag ]] && grep -q "the code review came back empty" "$stub/out.log"'

setup 'unused' $'**Ready to merge?** No' 5
run --skip-approach
expect "skip-approach: discussion fetch failure fails the run" '[[ $rc != 0 && -z $flag ]]'
expect "discussion fetch fails: exit 1, the run folder named, the lock released" \
	'[[ $rc == 1 && $(runs) == run-* && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'

setup 'unused' $'**Ready to merge?** No'
run --skip-approach
expect "skip-approach: one model call" '[[ $calls == 1 ]]'
expect "skip-approach: code prompt points to the discussion" 'grep -q "context/pr-discussion.md" "$stub/code-prompt.txt"'
expect "skip-approach: no approach in body" '[[ $rc == 0 && $body != *"Approach"* ]]'
expect "skip-approach: posts the code review and its decision" '[[ $flag == --request-changes && $body == *"**Ready to merge?** No"* ]]'
setup $'**Approach:** Sound' "$clean" 0 owner
run
expect "owner pass fails: run fails" '[[ $rc != 0 ]]'
expect "owner pass fails: no code review" '[[ $calls == 1 ]]'
expect "owner pass fails: nothing posted" '[[ -z $flag ]]'

setup $'**Approach:** Sound' "$clean" 0 code
run
expect "code review fails: run fails" '[[ $rc != 0 ]]'
expect "code review fails: nothing posted" '[[ -z $flag ]]'
expect "code review fails: names the session" 'grep -q "gh-pr-review/github.com/o/r/1/run-" "$stub/out.log"'
setup $'**Approach:** Sound' "$clean"
run --instructions 'Focus on db/ and $(skip) nits'
expect "instructions: owner prompt gets them" 'grep -qF "Focus on db/ and \$(skip) nits" "$stub/owner-prompt.txt"'
expect "instructions: code prompt gets them" 'grep -qF "Focus on db/ and \$(skip) nits" "$stub/code-prompt.txt"'
expect "instructions: owner prompt has them before the steps" '[[ $(grep -n -e "Reviewer instructions" -e "^## Steps" "$stub/owner-prompt.txt" | head -1) == *instructions* ]]'
expect "instructions: both prompts say not to quote them" 'grep -q "do not quote" "$stub/owner-prompt.txt" && grep -q "do not quote" "$stub/code-prompt.txt"'
expect "instructions: not posted" '[[ $rc == 0 && $body != *"Focus on db/"* ]]'

setup $'**Approach:** Sound' "$clean"
run
expect "no instructions: no section in either prompt" '! grep -q "Reviewer instructions" "$stub/owner-prompt.txt" "$stub/code-prompt.txt"'

setup 'unused' 'unused'
run --instructions
expect "instructions without a value: fails before any model call" '[[ $rc != 0 && $calls == 0 ]] && grep -q "requires" "$stub/out.log"'
setup 'unused' 'unused'
run --instructions --no-post
expect "instructions followed by a flag: fails, nothing posted" '[[ $rc != 0 && $calls == 0 && -z $flag ]]'
setup $'**Approach:** Sound' "$clean"
run --instructions $'- focus on db/\n- skip nits'
expect "instructions as a bullet list: accepted" '[[ $rc == 0 ]] && grep -qF -- "- skip nits" "$stub/code-prompt.txt"'
setup 'unused' 'unused'
run --instructions ' '
expect "blank instructions: fails before any model call" '[[ $rc != 0 && $calls == 0 ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes'
touch "$stub/git.far-base"
run
expect "merge-base past the depth: deepens the PR and the base once, then reviews" '[[ $rc == 0 && $calls == 2 && $(grep -c -- "--deepen 200" "$stub/git.deepened") == 2 ]] && grep -q "+refs/pull/1/head:refs/pr-review/github.com/o/r/1/head" "$stub/git.deepened" && grep -q "+refs/heads/main:refs/pr-review/github.com/o/r/1/base" "$stub/git.deepened"'
expect "merge-base past the depth: the deepen uses the credential helper, for the PR's host only" \
	'[[ $(grep -c " credential.helper= .*credential.https://github.com.helper=!gh auth git-credential" \
		"$stub/git.deepened") == 2 ]] &&
		! grep -q "credential.helper=!" "$stub/git.deepened"'
setup $'**Approach:** Sound' $'**Ready to merge?** Yes'
echo never >"$stub/git.far-base"
run
expect "merge-base still missing after the deepen: refuses, no review" '[[ $rc == 1 && $calls == 0 && -z $flag ]] && grep -q "Refusing to review a partial diff" "$stub/out.log"'

# ── round records
block=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** Yes with fixes\n\n'"$block"
run
expect "records: the code prompt asks for the findings block" 'grep -q "json findings" "$stub/code-prompt.txt"'
expect "records: the findings block is not posted" '[[ $rc == 0 && $body != *"json findings"* && $body == *"thing breaks"* ]]'
expect "records: one round marker is posted" '[[ $(grep -c "gh-pr-review:round" <<<"$body") == 1 ]]'
expect "records: the marker follows the generated marker" '[[ $body == "<!-- gh-pr-review generated -->"$'"'"'\n'"'"'"<!-- gh-pr-review:round "* ]]'
expect "records: round.json has the model findings" '[[ $(jq -r ".source, .round, .findings[0].id, .findings[0].file, .preview, .decision" <<<"$record" | paste -sd, -) == "model,1,F1,a.js,false,approve" ]]'
expect "records: posted.md is the posted body" '[[ -f $(prdir)/round-1/posted.md ]]'
expect "state: a posted run ends in round-1/, the path printed, the lock released" \
	'[[ $(runs) == round-1 && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/round-1" "$stub/out.log"'
old_umask=$(umask)
umask 022
run --no-post
umask "$old_umask"
expect "state: under umask 022, the PR folder and the run folder are 0700" \
	'[[ $rc == 0 && $(mode "$(prdir)") == drwx------ && $(runs) == preview-* && $(mode "$(prdir)/$(runs)") == drwx------ ]]'
sleep 60 &
live=$!
echo "$live" >"$stub/lock.pid"

run
expect "state: a live lock refuses a second run" \
	'[[ $rc == 1 && $calls == 0 && -z $flag && $(cat "$(prdir)/lock/pid") == "$live" ]] && no_session &&
		grep -qF "another review of this PR is running (pid $live)" "$stub/out.log"'
run --check
expect "state: --check takes no lock" '[[ $rc == 0 && $(cat "$(prdir)/lock/pid") == "$live" ]]'
kill "$live"
wait "$live" 2>/dev/null || true
run
expect "state: a stale lock is taken over" \
	'[[ $rc == 0 && -n $flag && $(runs) == round-1 && ! -e $(prdir)/lock ]] && grep -q "taking over the lock" "$stub/out.log"'
rm -f "$stub/lock.pid"
# GH_PR_REVIEW_STATE=./state: against the folder the run starts in, for the whole run (the review cds into the checkout).
GH_PR_REVIEW_STATE=./state run
rel="$stub/work/state/github.com/o/r/1"
expect "state: a relative GH_PR_REVIEW_STATE is the launch folder's, for the whole run" \
	'[[ $rc == 0 && -n $flag && -f $rel/round-1/posted.md && -f $rel/round-1/context/pr-body.md && -f $rel/round-1/round.json ]] &&
		grep -qF "Session: $rel/round-1" "$stub/out.log"'
expect "state: a relative GH_PR_REVIEW_STATE, the lock released and nothing in the checkout" \
	'[[ ! -e $rel/lock && ! -e $rel/round-1/repo/state && -z $(runs) ]]'
# XDG_STATE_HOME=./state, GH_PR_REVIEW_STATE unset: a relative XDG_STATE_HOME is invalid (XDG spec), so ignored: the
# default folder under HOME, nothing in the launch folder or the checkout.
rm -rf "$stub/work/state"
XDG_STATE_HOME=./state run
expect "state: a relative XDG_STATE_HOME is ignored, the default folder instead" \
	'[[ $rc == 0 && -n $flag && $(runs) == round-1 && -f $(prdir)/round-1/context/pr-body.md && -f $(prdir)/round-1/round.json ]] &&
		grep -qF "Session: $(prdir)/round-1" "$stub/out.log"'
expect "state: a relative XDG_STATE_HOME, the lock released and nothing in the launch folder or the checkout" \
	'[[ ! -e $(prdir)/lock && ! -e $stub/work/state && ! -e $(prdir)/round-1/repo/state ]]'

# The bullet has no location: a located one must match a block entry's location (block_covers_markdown).
block=$'```json findings\n[{"severity":"important","file":"secret/plan.md","line":3,"title":"SECRET note from the instructions"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### ⚠️ Important (Should Fix)\n- **Thing breaks.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: text only in the findings block is not posted" \
	'[[ $rc == 0 && $body == *"gh-pr-review:round"* && $body != *SECRET* && $body != *secret/plan.md* ]]'
expect "records: round.json keeps it" '[[ $(jq -r ".source, .findings[0].title" <<<"$record" | paste -sd, -) == "model,SECRET note from the instructions" ]]'

setup $'**Approach:** Sound' "$(head -c 59990 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** No'
run
expect "records: no room for the marker posts the header only, with a warning" \
	'[[ $rc == 0 && $body == "<!-- gh-pr-review generated -->"$'"'"'\n'"'"'"**Approach:** Sound"* && $body != *"gh-pr-review:round"* ]] &&
		grep -q "no room for its round marker" "$stub/out.log"'
expect "records: round.json keeps the posted record" '[[ $(jq -r ".round, .preview, .decision" <<<"$record" | paste -sd, -) == "1,false,request-changes" ]]'
# GitHub has no record of this round, so the warning tells where the local one is: a place that is still there once the
# run folder has its final name. Every path the warning names exists after the run, and its round.json is in the
# run folder printed at the end.
warned_paths_exist() {
	local warn w
	warn=$(grep -A1 "no room for its round marker" "$stub/out.log" | sed -n 2p)
	[[ "$warn" == *round.json* ]] || return 1
	for w in $warn; do
		w=${w%[.,:]}
		[[ "$w" != /* || -e "$w" ]] || return 1
	done
}
expect "records: no room for the marker, the record the warning points to is there after the run" \
	'warned_paths_exist && grep -q "round.json.*Session" "$stub/out.log" &&
		[[ -f "$(sed -n "s/^    Session: //p" "$stub/out.log" | tail -1)/round.json" ]]'

# Room for the minimal marker, not for the counts: the marker says the findings are missing, and the counts come back
# from the Markdown.
setup $'**Approach:** Sound' $'#### 🚨 Critical (Must Fix Before Merge)\n- **`a.js:1` — boom.**\n\n'"$(head -c 59600 /dev/zero | tr '\0' x)"$'\n\n**Ready to merge?** No'
run
expect "records: no room for the counts posts the minimal marker" \
	'[[ $rc == 0 && $(sed -n 2p <<<"$body") == "<!-- gh-pr-review:round {\"schema\":1,\"round\":1,\"findings_dropped\":true,\"last_ids\":{\"F\":1,\"L\":0}} -->" ]] &&
		! grep -q "no room for its round marker" "$stub/out.log"'
jq -n --arg body "$body" '[{id: 1, user: {login: "me", type: "User"}, state: "CHANGES_REQUESTED", commit_id: "head1",
	submitted_at: "2026-05-01T10:00:00Z", body: $body}]' >"$stub/rest-reviews.json"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 --json >"$stub/rounds.json" 2>"$stub/out.log") && rc=0 || rc=$?
expect "records: a minimal marker reads back with the Markdown's counts and findings_dropped" \
	'[[ $rc == 0 && $(jq -c ".records[0] | [.round, .findings_dropped, .counts.critical, .counts.open_blocking, .last_ids.F, has(\"findings\")]" "$stub/rounds.json") == "[1,true,1,1,1,false]" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** No'
run
expect "records: no block falls back to parsing" '[[ $rc == 0 && $(jq -r ".source, .findings[0].severity, .counts.open_blocking" <<<"$record" | paste -sd, -) == "parsed,critical,1" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** Yes with fixes\n\n```json findings\n[{"level":"critical","file":"b.js","line":9,"title":"data loss"}]\n```'
run
expect "records: an unusable block entry falls back to parsing the whole round" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,b.js" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`n.go:4` — Nil dereference.**\n\n**Ready to merge?** No\n\n```json findings\n[{"id":"F999","status":"open","title":"Nil dereference"}]\n```'
run
expect "records: an invented ID without a severity falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .findings[0].id, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,F1,n.go" ]]'

setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** Yes with fixes\n\n```json findings\n[]\n```'
run
expect "records: an empty block next to a Critical bullet falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .counts.open_blocking, .findings[0].file" <<<"$record" | paste -sd, -) == "parsed,1,1,b.js" ]] &&
		grep -q "does not match the review" "$stub/out.log"'

# Two JSON values in one fence: not one array, so the Markdown is the record, and the marker is posted.
block=$'```json findings\n[]\n[{"severity":"critical","file":"b.js","line":9,"title":"data loss"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`b.js:9` — data loss.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: two JSON values in the findings block fall back to the Markdown, with a record and a marker" \
	'[[ $rc == 0 && $(jq -r ".source, .counts.critical, .preview" <<<"$record" | paste -sd, -) == "parsed,1,false" &&
		$body == *"gh-pr-review:round"* ]] && grep -q "does not match the review" "$stub/out.log"'

block=$'```json findings\n[{"severity":"critical","file":"a.go","line":10,"title":"one"},{"severity":"critical","file":"a.go","line":10,"title":"two"}]\n```'
setup $'**Approach:** Sound' $'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`a.go:10` — one.**\n- **`b.go:11` — two.**\n\n**Ready to merge?** No\n\n'"$block"
run
expect "records: a block repeating one blocker's location falls back to the Markdown" \
	'[[ $rc == 0 && $(jq -c "[.source, [.findings[] | .file]]" <<<"$record") == "[\"parsed\",[\"a.go\",\"b.go\"]]" ]]'

# A real reply (PR #8, round 4): the Markdown gives ranges (gh-pr-review:974–977), the block a line inside each.
setup $'### Approach\n**Approach:** Questionable' "$(cat "$root/tests/fixtures/reviews/pr8-round4-model.md")"
run
expect "records: Markdown ranges match the block's lines inside them, so the block is the record" \
	'[[ $rc == 0 && $(jq -c "[.source, (.findings | length), [.findings[].line], .counts.open_blocking]" <<<"$record") == \
		"[\"model\",7,[976,1031,260,88,885,173,129],4]" ]] && ! grep -q "does not match the review" "$stub/out.log"'

setup $'### Approach\n**Approach:** Rethink' 'never used'
run
expect "records: a Rethink has no code review" '[[ $(jq -r ".code_review, .counts.open_blocking" <<<"$record" | paste -sd, -) == "false,null" ]]'
expect "records: a Rethink posts its marker" '[[ $body == *"gh-pr-review:round"* ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"severity":"minor","file":"c.js","line":1,"title":"nit"}]\n```'
prev='{"schema":1,"round":2,"head_sha":"old","findings":[{"id":"F1","severity":"minor","status":"new"},{"id":"F3","severity":"important","status":"new"}]}'
jq -n --arg prev "<!-- gh-pr-review:round $prev -->" '[
	{user: {login: "x", type: "User"}, state: "COMMENTED", commit_id: "c1", submitted_at: "2026-01-01T00:00:00Z", body: "<!-- gh-pr-review generated -->\nold round"},
	{user: {login: "y", type: "User"}, state: "COMMENTED", commit_id: "c2", submitted_at: "2026-01-02T00:00:00Z", body: "a human review"},
	{user: {login: "x", type: "User"}, state: "COMMENTED", commit_id: "old", submitted_at: "2026-01-03T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $prev + "\nround two")}]' >"$stub/rest-reviews.json"
run
expect "records: earlier generated reviews count as rounds" '[[ $(jq -r ".round" <<<"$record") == 3 ]]'
expect "records: finding IDs continue from the previous record" '[[ $(jq -r ".findings[0].id, .previous_head_sha" <<<"$record" | paste -sd, -) == "F4,old" ]]'

# F7 two rounds back; the last marker was compacted (no findings) by an older version (no last_ids).
compacted='{"schema":1,"round":2,"head_sha":"old","findings_dropped":true,"counts":{"open_blocking":0,"critical":0,"important":0,"minor":0}}'
jq -n --arg r1 '<!-- gh-pr-review:round {"schema":1,"round":1,"findings":[{"id":"F7","severity":"minor"}]} -->' \
	--arg r2 "<!-- gh-pr-review:round $compacted -->" '[
	{user: {login: "x"}, commit_id: "c1", submitted_at: "2026-01-01T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $r1)},
	{user: {login: "x"}, commit_id: "old", submitted_at: "2026-01-02T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n" + $r2)}]' \
	>"$stub/rest-reviews.json"
run
expect "records: IDs continue after the highest in the whole history" \
	'[[ $(jq -c "[.round, .findings[0].id, .last_ids.F]" <<<"$record") == "[3,\"F8\",8]" ]]'
expect "records: the marker keeps last_ids" '[[ $body == *"\"last_ids\":{\"F\":8,\"L\":0}"* ]]'

setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[]\n```'
run --no-post
expect "records: --no-post keeps a preview record and posts nothing" '[[ -z $flag && $(jq -r ".preview, .decision" <<<"$record" | paste -sd, -) == "true,null" ]]'
expect "state: a --no-post run ends in preview-<time>/, the path printed" \
	'[[ $(runs) =~ ^preview-[0-9]{8}T[0-9]{6}$ ]] && grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'

# A jq that breaks the record: it fails, or prints a non-record, when asked to build one; or (posted) it fails the
# final build of the posted record. Other calls pass through.
break_record() { # fail | junk | posted
	local real
	real=$(PATH="${PATH#"$stub/bin:"}" command -v jq)
	cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
for a in "\$@"; do
	if [[ $1 != posted && "\$a" == *'build_record(\$meta'* ]]; then [[ $1 == fail ]] && exit 5; echo '{"round":"x"}'; exit 0; fi
	if [[ $1 == posted && "\$a" == *'.preview = false'* ]]; then exit 5; fi
done
exec "$real" "\$@"
S
	chmod +x "$stub/bin/jq"
}
for mode in fail junk; do
	setup $'**Approach:** Sound' "$clean"
	break_record "$mode"
	run
	expect "record $mode: the review is still posted, without a marker" \
		'[[ $rc == 0 && $body == *"Ready to merge?"* && $body != *"gh-pr-review:round"* ]] &&
			grep -q "could not write the round record" "$stub/out.log"'
	expect "record $mode: no record, so a bare yes comments instead of approving" \
		'[[ $flag == --comment && -z $record ]] && grep -q "posting as comment, not approve" "$stub/out.log"'
done

setup $'**Approach:** Sound' "$clean"
break_record posted
run_tty "Post as review" ""
expect "posted record fails, default approve taken at the prompt: posts as comment, without a marker" \
	'[[ $rc == 0 && $flag == --comment && $body != *"gh-pr-review:round"* ]] &&
		grep -q "posting as comment, not approve" "$stub/out.log" && grep -q "Enter = approve" "$stub/out.log"'
run_tty "Post as review" a
expect "posted record fails, approve typed at the prompt: stays an approval" '[[ $rc == 0 && $flag == --approve ]]'

# A valid preview that is gone by the time the review is posted: no posted record, so no marker and no automatic
# approval; an approval chosen at the prompt stays.
setup $'**Approach:** Sound' "$clean"
touch "$stub/record.vanish"
run
expect "preview emptied before posting: a bare yes posts as comment, without a marker" \
	'[[ $rc == 0 && $flag == --comment && $body == *"Ready to merge?"* && $body != *"gh-pr-review:round"* ]] &&
		grep -q "could not write the posted round record" "$stub/out.log" && grep -q "posting as comment, not approve" "$stub/out.log"'
run_tty "Post as review" a
expect "preview emptied before posting, approve typed at the prompt: stays an approval" '[[ $rc == 0 && $flag == --approve ]]'

# ── loop check
rounds_with() { # blocking per earlier round... -> REST reviews whose markers carry those counts
	local i=0 b out='[]' rec
	for b in "$@"; do
		i=$((i + 1))
		rec=$(jq -cn --argjson r "$i" --argjson b "$b" '{schema: 1, source: "model", round: $r, head_sha: "h\($r)",
			posted_at: "2026-01-0\($r)T00:00:00Z", approach: "sound", ready: "no", code_review: true, findings: [],
			counts: {open_blocking: $b, critical: 0, important: $b, minor: 0}}')
		out=$(jq -c --arg rec "$rec" --argjson r "$i" '. + [{id: $r, user: {login: "me", type: "User"}, commit_id: "h\($r)",
			submitted_at: "2026-01-0\($r)T00:00:00Z",
			body: ("<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + $rec + " -->\nround")}]' <<<"$out")
	done
	echo "$out"
}
comment_by() { # login type -> one issue comment after the last round
	jq -n --arg login "$1" --arg type "$2" '[{user: {login: $login, type: $type}, created_at: "2026-02-01T00:00:00Z", body: "a reply"}]'
}

setup $'**Approach:** Sound' "$clean"
rounds_with 9 12 8 10 >"$stub/rest-reviews.json"
run
expect "loop stop: exit 3 with -y" '[[ $rc == 3 && $calls == 0 && -z $flag ]]'
expect "loop stop: no clone" 'no_session'
expect "loop stop: the diagnosis" 'grep -q "Loop check for round 5: stop" "$stub/out.log"'
expect "loop stop: the diagnosis in loop-check.md" '[[ $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]]'
run_no_y
expect "loop stop: no terminal, no prompt, exit 3" '[[ $rc == 3 && $calls == 0 ]] && ! grep -q "anyway? \[y/N\]" "$stub/out.log"'
run_tty "anyway?" $'\004'
expect "loop stop, in a terminal: end of input (Ctrl-D) is no, exit 3, the diagnosis saved" \
	'[[ $rc == 3 && $calls == 0 && $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]] &&
		grep -q "Stopped by the loop check." "$stub/out.log" && no_session'
run --force-round
expect "loop stop: --force-round runs the round" '[[ $rc == 0 && $calls == 2 && $(jq -r ".forced, .round, .loop.decision" <<<"$record" | paste -sd, -) == "true,5,stop" ]]'
expect "loop stop: a forced round shows the progress line, not the loop line" '[[ $body == *"### Round 5 · since round 4"*"loop: ready"* && $body != *"**Loop:**"* && $body != *"**Next:**"* ]]'
comment_by dave User >"$stub/rest-comments.json"
run
expect "loop stop: a comment by another person lifts it" '[[ $rc == 0 && $calls == 2 && $(jq -r ".loop.decision" <<<"$record") == warn ]]'
echo '[]' >"$stub/rest-comments.json"
rounds_with 9 12 8 10 | jq -c '. + [{user: {login: "dave", type: "User"}, state: "COMMENTED", commit_id: "h4",
	submitted_at: "2026-02-01T00:00:00Z", body: "Why does this post\n<!-- gh-pr-review generated -->\nin the body?"}]' \
	>"$stub/rest-reviews.json"
run
expect "loop stop: a human review quoting the marker is not a round, and lifts it" \
	'[[ $rc == 0 && $calls == 2 && $(jq -r ".round, .loop.decision" <<<"$record" | paste -sd, -) == "5,warn" ]]'
rounds_with 9 12 8 10 >"$stub/rest-reviews.json"
comment_by bob User >"$stub/rest-comments.json"
run
expect "loop stop: the PR author's comment does not lift it" '[[ $rc == 3 && $calls == 0 ]]'
comment_by ci-helper Bot >"$stub/rest-comments.json"
run
expect "loop stop: a bot's comment does not lift it" '[[ $rc == 3 && $calls == 0 ]]'
echo 'not json' >"$stub/rest-comments.json"
run
expect "loop stop: unreadable comments keep the stop, with a warning" '[[ $rc == 3 && $calls == 0 ]] && grep -q "could not read the PR" "$stub/out.log"'
echo '[]' >"$stub/rest-comments.json"
old_umask=$(umask)
umask 022
run --check
umask "$old_umask"
expect "--check: stop exits 3 without clone or pi" '[[ $rc == 3 && $calls == 0 ]] && no_session && grep -q "Loop check for round 5: stop" "$stub/out.log"'
expect "--check: a stop writes loop-check.md" '[[ $(head -1 "$(prdir)/loop-check.md") == "Loop check for round 5: stop" ]]'
expect "--check: under umask 022, the PR folder it makes is 0700" '[[ $(mode "$(prdir)") == drwx------ ]]'

(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 --check --json >"$stub/check.json" 2>/dev/null) && rc=0 || rc=$?
expect "--check --json: stdout is the decision JSON only" '[[ $rc == 3 && $(jq -r ".decision, .label, .next_round" "$stub/check.json" | paste -sd, -) == "stop,churning,5" ]]'

setup $'**Approach:** Sound' "$clean"
rounds_with 9 12 8 >"$stub/rest-reviews.json"
run
expect "loop warn: the round runs" '[[ $rc == 0 && $calls == 2 ]]'
expect "loop warn: the progress line comes right after the markers" '[[ $(sed -n 3p <<<"$body") == "### Round 4 · since round 3" && $body != *"**Loop:**"* ]]'
expect "loop warn: the decision still comes from Ready to merge" '[[ $flag == --approve ]]'
run --check
expect "--check: warn exits 0, no model call, no loop-check.md" '[[ $rc == 0 && $calls == 0 && ! -e $(prdir)/loop-check.md ]]'

setup $'**Approach:** Sound' "$clean"
rounds_with 2 >"$stub/rest-reviews.json"
jq '.[0].commit_id = "head1" | .[0].body |= sub("\"head_sha\":\"h1\""; "\"head_sha\":\"head1\"")' "$stub/rest-reviews.json" >"$stub/r.json"
mv "$stub/r.json" "$stub/rest-reviews.json"
run
expect "no new commits: exit 5, no clone" '[[ $rc == 5 && $calls == 0 ]] && no_session'
run --check
expect "--check: no new commits exits 5" '[[ $rc == 5 ]]'
run_tty "anyway?" n
expect "no new commits, in a terminal: asks, and no exits 5" \
	'[[ $rc == 5 && $calls == 0 ]] && grep -q "Run round 2 anyway? \[y/N\]" "$stub/out.log" && no_session'
run_tty "anyway?" y "Post as review" ""
expect "no new commits, in a terminal: yes runs the round, marked forced" \
	'[[ $rc == 0 && $calls == 2 && $(jq -r ".round, .forced" <<<"$record" | paste -sd, -) == "2,true" ]]'
run --force-round
expect "no new commits: --force-round runs" '[[ $rc == 0 && $calls == 2 && $(jq -r ".forced" <<<"$record") == true ]]'

# The last round on this head was a Rethink: the code was never reviewed.
setup 'unused' "$clean"
jq -n '[{schema: 1, round: 1, head_sha: "head1", approach: "rethink", code_review: false,
	counts: {open_blocking: null}}] | map({user: {login: "ann", type: "User"}, commit_id: "head1",
	submitted_at: "2026-01-01T00:00:00Z", body: ("<!-- gh-pr-review generated -->\n<!-- gh-pr-review:round " + tojson + " -->\nx")})' \
	>"$stub/rest-reviews.json"
run --skip-approach
expect "after a Rethink on this head: --skip-approach runs the code review" \
	'[[ $rc == 0 && $calls == 1 && $(jq -r ".round, .forced" <<<"$record" | paste -sd, -) == "2,false" ]]'
run --skip-approach --check
expect "after a Rethink on this head: --skip-approach --check exits 0" '[[ $rc == 0 && $calls == 0 ]]'
run
expect "after a Rethink on this head: a full run has nothing new" '[[ $rc == 5 && $calls == 0 ]]'

# Overlapping runs: round 2, by ann, lands while this review runs. This one never posts on top of it.
overlap() {
	setup $'**Approach:** Sound' $'**Ready to merge?** Yes\n\n```json findings\n[{"severity":"minor","title":"nit"}]\n```'
	rounds_with 2 >"$stub/rest-reviews.json"
	rounds_with 2 3 | jq -c '.[1].user.login = "ann" | .[1].body |= sub("\"findings\":\\[\\]"; "\"findings\":[{\"id\":\"F5\"}]")' \
		>"$stub/reviews.after"
}
overlap
run
expect "overlap, -y: nothing posted, exit 6, session kept" \
	'[[ $rc == 6 && -z $flag && $(jq -r .preview <<<"$record") == true ]] && grep -q "round 2 by ann" "$stub/out.log"'
expect "overlap, -y: the run keeps its run-<time>/ folder, and releases the lock" \
	'[[ $(runs) =~ ^run-[0-9]{8}T[0-9]{6}$ && ! -e $(prdir)/lock ]] && grep -qF "Session: $(prdir)/$(runs)" "$stub/out.log"'
overlap
run_tty "Post as review" ""
expect "overlap, in a terminal: no prompt, nothing posted, exit 6" \
	'[[ $rc == 6 && -z $flag ]] && grep -q "round 2 by ann" "$stub/out.log" && ! grep -q "Post anyway" "$stub/out.log"'

# Same count, other rounds: review 10 was the history; at the recheck its generated header is edited out and review 11,
# a new round by ann, is there. One round then, one round now, but not the same one.
setup $'**Approach:** Sound' "$clean"
rounds_with 2 | jq -c '.[0].id = 10' >"$stub/rest-reviews.json"
jq -c '.[0].body |= sub("^<!-- gh-pr-review generated -->\n"; "") | . + [{id: 11, user: {login: "ann", type: "User"},
	state: "COMMENTED", commit_id: "h1", submitted_at: "2026-01-05T00:00:00Z",
	body: "<!-- gh-pr-review generated -->\n**Ready to merge?** No"}]' "$stub/rest-reviews.json" >"$stub/reviews.after"
run
expect "overlap, same count but another round: nothing posted, exit 6, the new round named" \
	'[[ $rc == 6 && -z $flag && $(jq -r .preview <<<"$record") == true ]] && grep -q "round 1 by ann" "$stub/out.log"'
rounds_with 2 | jq -c '.[0].id = 10' >"$stub/rest-reviews.json"
jq -c '.[0].body |= sub("^<!-- gh-pr-review generated -->\n"; "")' "$stub/rest-reviews.json" >"$stub/reviews.after"
run
expect "overlap, a round that is no longer one: nothing posted, exit 6" \
	'[[ $rc == 6 && -z $flag ]] && grep -q "rounds changed while this review ran" "$stub/out.log"'

# Only trusted reviews are rounds: an owner's, member's or collaborator's, or this account's.
untrusted() { # login association commit -> one generated review
	jq -n --arg login "$1" --arg assoc "$2" --arg commit "$3" '[{id: 7, user: {login: $login, type: "User"},
		author_association: $assoc, state: "COMMENTED", commit_id: $commit, submitted_at: "2026-01-05T00:00:00Z",
		body: "<!-- gh-pr-review generated -->\n**Ready to merge?** No"}]'
}
setup $'**Approach:** Sound' "$clean"
untrusted eve CONTRIBUTOR head1 >"$stub/rest-reviews.json"
run --check
expect "trust: an outsider's generated review on this head is not a round: --check runs, and names it" \
	'[[ $rc == 0 ]] && grep -q "Loop check for round 1: run" "$stub/out.log" &&
		[[ $(grep -c "ignored: 1 generated review by @eve (not a member or collaborator of the repo)" "$stub/out.log") == 1 ]]'
run
expect "trust: an outsider's generated review on this head: the review runs as round 1 and is posted" \
	'[[ $rc == 0 && $calls == 2 && $flag == --approve && $(jq -r .round <<<"$record") == 1 ]] &&
		[[ $(grep -c "ignored: 1 generated review by @eve" "$stub/out.log") == 1 ]]'
untrusted me CONTRIBUTOR head1 >"$stub/rest-reviews.json"
run
expect "trust: this account's review counts where it is only a contributor: nothing new" '[[ $rc == 5 && $calls == 0 ]]'
# This account's login can't be read: its own rounds would be missed, so nothing runs. A review run reads it once, at
# the preflight, on the PR's host: a failure stops the run there.
echo 1 >"$stub/user.fail"
run --check
expect "trust: the login read fails: --check exits 1 at the preflight and says why" \
	'[[ $rc == 1 && $calls == 0 ]] && no_session && grep -qF "gh not authenticated" "$stub/out.log" &&
		! grep -q "Loop check" "$stub/out.log"'
echo 1 >"$stub/user.fail"
run
expect "trust: the login read fails: the review exits 1 at the preflight, with no clone and no model call" \
	'[[ $rc == 1 && $calls == 0 && -z $flag ]] && no_session && grep -qF "gh not authenticated" "$stub/out.log" &&
		[[ $(grep -c "api --hostname github.com user" "$stub/gh.calls") == 1 ]]'
# rounds reads it with one retry.
login_error="could not read the account running the tool, so the round history can't be checked; check gh auth and"
login_error+=" network"
echo 1 >"$stub/user.fail"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 >"$stub/out.log" 2>&1) && rc=0 || rc=$?
expect "trust: the login read fails once: rounds' retry reads it" \
	'[[ $rc == 0 ]] && ! grep -qF "$login_error" "$stub/out.log"'
echo 2 >"$stub/user.fail"
(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
	"$ext_bash" "$root/gh-pr-review" rounds https://github.com/o/r/pull/1 >"$stub/out.log" 2>&1) && rc=0 || rc=$?
expect "trust: the login read fails twice: rounds exits 1 and says why" \
	'[[ $rc == 1 ]] && grep -qF "$login_error" "$stub/out.log" && ! grep -q "^next round" "$stub/out.log"'
rm -f "$stub/user.fail"
untrusted eve NONE head1 | jq '.[0].user.login = "eve2"' >"$stub/reviews.after"
echo '[]' >"$stub/rest-reviews.json"
run
expect "trust: an outsider's generated review during the review is no overlap: posted" '[[ $rc == 0 && $flag == --approve ]]'

# The history can't be read again before posting: one retry, then nothing is posted.
setup $'**Approach:** Sound' "$clean"
echo 1 >"$stub/reviews.fail.after"
run
expect "final history read fails once: the retry reads it, and the review is posted" '[[ $rc == 0 && $flag == --approve ]]'
echo 2 >"$stub/reviews.fail.after"
run
expect "final history read fails twice: exit 1, nothing posted, the session kept" \
	'[[ $rc == 1 && -z $flag && $(jq -r .preview <<<"$record") == true ]] &&
		grep -q "history could not be verified; nothing was posted" "$stub/out.log" && ! grep -q "exit 6" "$stub/out.log"'
echo 2 >"$stub/reviews.fail.after"
run_tty "Post as review" ""
expect "final history read fails twice, in a terminal: exit 1, nothing posted" '[[ $rc == 1 && -z $flag ]]'

# The history is read again, but rebuilding a round from it fails (the reconciling jq): that is a failed read too.
setup $'**Approach:** Sound' "$clean"
rounds_with 2 >"$stub/rest-reviews.json"
cat >"$stub/bin/jq" <<S
#!/usr/bin/env bash
if [[ -f "$stub/jq.fail" ]]; then for a in "\$@"; do [[ "\$a" == *'reconcile_record('* ]] && exit 5; done; fi
exec "$(command -v jq)" "\$@"
S
chmod +x "$stub/bin/jq"
touch "$stub/jq.fail.after"
run
expect "final history read cannot rebuild a round: exit 1, nothing posted" \
	'[[ $rc == 1 && -z $flag && $(jq -r .preview <<<"$record") == true ]] &&
		grep -q "history could not be verified; nothing was posted" "$stub/out.log"'

setup $'**Approach:** Sound' "$clean"
run
expect "first round: round 1, no loop line" '[[ $rc == 0 && $(jq -r ".round, .loop.decision, .forced" <<<"$record" | paste -sd, -) == "1,run,false" && $body != *"**Loop:**"* ]]'
run --check
expect "--check: no rounds yet exits 0" '[[ $rc == 0 ]]'
run --json
expect "--json without --check: fails" '[[ $rc == 1 && $calls == 0 ]]'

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
remark() { # jq filter on round.json -> the review's marker replaced by it
	jq --arg m "<!-- gh-pr-review:round $(jq -c "$1" <<<"$record") -->" \
		'.[-1].body |= (split("\n") | .[1] = $m | join("\n"))' "$stub/rest-reviews.json" >"$stub/r.json"
	mv "$stub/r.json" "$stub/rest-reviews.json"
}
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
post_back() { # <commit> <date>: the body just posted, as a submitted review in the REST reviews and the discussion
	jq -c --arg body "$body" --arg c "$1" --arg d "$2" '. + [{id: (length + 1), user: {login: "me", type: "User"},
		state: "COMMENTED", commit_id: $c, submitted_at: $d, body: $body}]' "$stub/rest-reviews.json" >"$stub/r.tmp" &&
		mv "$stub/r.tmp" "$stub/rest-reviews.json"
	jq -c --arg body "$body" --arg d "$2" '.reviews += [{author: {login: "me"}, state: "COMMENTED", submittedAt: $d,
		body: $body}]' "$stub/discussion.json" >"$stub/d.tmp" && mv "$stub/d.tmp" "$stub/discussion.json"
}
r1=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`c.js:9` — data loss.**\n'
r1+=$'#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** No\n\n'
r1+=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"},'
r1+=$'{"severity":"critical","file":"c.js","line":9,"title":"data loss"}]\n```'
setup $'**Approach:** Sound' "$r1"
echo "$H1" >"$stub/heads"
echo "$B1" >"$stub/git.base"
run
expect "three rounds: round 1 posted" '[[ $rc == 0 && $(jq -r "[.findings[] | .id + \":\" + .file] | join(\" \")" <<<"$record") == "F1:a.js F2:c.js" ]]'
post_back "$H1" 2026-06-01T10:00:00Z
# Round 2 leaves F1 out of both the block and the Markdown: carried, not re-checked, and its file and title appear
# nowhere in the body, so the marker drops them. F2's title is not shown word for word either.
r2=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **F2 · `c.js:9`** — still loses data.\n'
r2+=$'#### ⚠️ Important (Should Fix)\n*(none found)*\n#### 💡 Minor (Nice to Have)\n- **`d.js:4`** — typo in a comment.\n\n'
r2+=$'**Ready to merge?** No\n\n```json findings\n[{"id":"F2","status":"open","severity":"critical","file":"c.js","line":9,'
r2+=$'"title":"data loss","in_delta":false,"later":false},{"id":null,"status":"new","severity":"minor","file":"d.js",'
r2+=$'"line":4,"title":"typo in a comment","in_delta":true,"later":false}]\n```'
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

# ── a local clone, with real git ──
# The stub git goes: https://github.com/o/r.git is a local bare repo (insteadOf), and ~/repos/r its clone.
# The PR's state folder stays from run to run, as on a real machine: a later round finds its worktree in pr.json.
run_local() { # [extra args...]: a run without --fresh
	: >"$stub/pi.calls"
	rm -f "$stub/posted.json" "$stub/heads.n"
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 -y "$@" >"$stub/out.log" 2>&1) && rc=0 || rc=$?
	collect
	# The record of this run only: the earlier rounds' folders are still there.
	record=$(cat "$(sed -n 's/^    Session: //p' "$stub/out.log" | tail -1)/round.json" 2>/dev/null || true)
}
# The real-git cases run without the stub git, with real_git_env.
real_git_env() { # the fixture repos and the run use this stub's git config only: no signing, hooks or other settings
	# of mine, from files or the environment
	unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
		GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT \
		"${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}" GIT_NO_REPLACE_OBJECTS
	export HOME="$stub/home" XDG_CONFIG_HOME="$stub/home/.config" GIT_CONFIG_NOSYSTEM=1 \
		GIT_CONFIG_GLOBAL="$stub/home/.gitconfig"
	export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@x GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@x
}
setup $'**Approach:** Sound' "$r1"
rm "$stub/bin/git"
real_git_env
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$stub/remote.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r.git
seed() { git -C "$stub/seed" "$@"; }
git init -q -b main "$stub/seed"
echo one >"$stub/seed/a.js"
seed add a.js
seed commit -q -m one
seed checkout -q -b h
echo two >>"$stub/seed/a.js"
seed commit -q -am two
git init -q --bare -b main "$stub/remote.git"
seed push -q "$stub/remote.git" main h h:refs/pull/1/head
clone="$stub/home/repos/r"
git clone -q https://github.com/o/r.git "$clone"
mine() { # my clone's branches, HEAD, remote-tracking refs and status
	git -C "$clone" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/pr-review/' || true
	git -C "$clone" symbolic-ref HEAD
	git -C "$clone" status --porcelain
}
before=$(mine)
LH1=$(seed rev-parse h) LB1=$(seed rev-parse main)
echo "$LH1" >"$stub/heads"
# Next to my clone's real folder, symlinks resolved (a temp folder's path may go through one).
wt="$(cd "$stub" && pwd -P)/home/repos/r.reviews/github.com/o/r/h/1"
run_local
expect "local clone: found by the scan" '[[ $rc == 0 ]] && grep -qF "clone: $clone (scan)" "$stub/out.log"'
expect "local clone: pi runs in the review worktree, at the PR head" \
	'[[ $(cat "$stub/pi.pwd") == "$wt" && $(git -C "$wt" rev-parse HEAD) == "$LH1" && $commit == "$LH1" ]]'
expect "local clone: a posted round sets refs/pr-review/github.com/o/r/1/round-1 and its base" \
	'[[ $(git -C "$clone" rev-parse refs/pr-review/github.com/o/r/1/round-1 refs/pr-review/github.com/o/r/1/round-1-base | paste -sd, -) == "$LH1,$LB1" ]]'
expect "local clone: my branches, HEAD, origin refs and status are unchanged" '[[ $(mine) == "$before" ]]'
post_back "$LH1" 2026-06-01T10:00:00Z
# The author rebases onto a new main commit and force-pushes.
seed checkout -q main
echo base >"$stub/seed/b.js"
seed add b.js
seed commit -q -m base
seed checkout -q h
seed rebase -q main
seed push -q -f "$stub/remote.git" main h h:refs/pull/1/head
LH2=$(seed rev-parse h)
echo "$LH2" >"$stub/heads"
# The author also renames the branch: the PR's default path changes, the saved one does not.
seed push -q "$stub/remote.git" h:h-renamed
echo h-renamed >"$stub/head-ref"
printf '%s' "$r2" >"$stub/review.out"
echo scratch >"$wt/a.js"
run_local --clone "$clone/"
expect "local clone: a dirty worktree is reset, with a warning in the output and in the run folder" \
	'[[ $(git -C "$wt" status --porcelain) == "" ]] && grep -qF "review worktree was dirty; resetting it: $wt" "$stub/out.log" &&
		grep -qF "review worktree was dirty; resetting it: $wt" "$(prdir)/round-2/warnings.txt"'
expect "local clone: round 2 after a force-push is rebased, in the same worktree" \
	'grep -qF "clone: $clone (override)" "$stub/out.log" && [[ $rc == 0 && $(jq -r ".round, .mode" <<<"$record" | paste -sd, -) == "2,rebased" && $(cat "$stub/pi.pwd") == "$wt" ]] &&
		grep -qF "git range-diff $LB1..$LH1" "$stub/code-prompt.txt"'
expect "local clone: round 2 reuses the saved worktree after a branch rename; round 1's folder and pr.json stay" \
	'[[ ! -e "$stub/home/repos/r.reviews/github.com/o/r/h-renamed" && -d "$(prdir)/round-1" &&
		$(jq -r "[.worktree, .head_branch] | join(\",\")" "$(prdir)/pr.json") == "$wt,h-renamed" ]]'
expect "local clone: round-1 keeps the old head, round-2 the new one" \
	'[[ $(git -C "$clone" rev-parse refs/pr-review/github.com/o/r/1/round-1 refs/pr-review/github.com/o/r/1/round-2 | paste -sd, -) == "$LH1,$LH2" ]]'
expect "local clone: still unchanged after two rounds" '[[ $(mine) == "$before" ]]'

# GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE exported by the caller (a hook, an editor's task) name another repo: the
# run clears them first, so it reviews in its worktree and that repo is untouched. GIT_CONFIG=/dev/null too: kept,
# `git config` would see none of my clone's settings (its remotes, so no clone of the repo is found).
other="$stub/other"
git init -q -b main "$other"
echo x >"$other/x"
git -C "$other" add x
git -C "$other" commit -q -m x
echo y >"$other/y"
other_state() {
	git -C "$other" for-each-ref --format='%(refname) %(objectname)'
	git -C "$other" status --porcelain
	git -C "$other" config --local --list
	git -C "$other" worktree list --porcelain
	cksum <"$other/.git/index"
	ls "$other/.git"
}
other_before=$(other_state)
export GIT_DIR="$other/.git" GIT_WORK_TREE="$other" GIT_INDEX_FILE="$other/.git/index" GIT_CONFIG=/dev/null
run_local --no-post --force-round
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG
expect "local clone: GIT_DIR, GIT_INDEX_FILE and GIT_CONFIG from the caller are cleared; that repo is untouched" \
	'[[ $rc == 0 && $(cat "$stub/pi.pwd") == "$wt" && $(grep -c "clone: $clone (scan)" "$stub/out.log") == 1 && $(other_state) == "$other_before" && $(mine) == "$before" ]]'

# A whole round runs no automatic maintenance in my clone: above its auto-gc threshold (more packs than
# gc.autoPackLimit=1, gc in the foreground), a worktree of mine on a volume that is not mounted, its index older than
# gc.worktreePruneExpire, keeps its registration. A fetch's `gc --auto` would prune it.
git -C "$clone" config gc.autoPackLimit 1
git -C "$clone" config gc.autoDetach false
git -C "$clone" config maintenance.autoDetach false
offline="$(cd "$stub" && pwd -P)/offline"
git -C "$clone" worktree add -q --detach "$offline" HEAD
offline_admin=$(git -C "$offline" rev-parse --git-dir)
rm -rf "$offline"
for n in 1 2; do
	echo "pack $n" | git -C "$clone" hash-object -w --stdin | git -C "$clone" pack-objects -q "$clone/.git/objects/pack/pack" >/dev/null
done
touch -t 200001010000 "$offline_admin/index"
run_local --no-post --force-round
expect "local clone: no automatic maintenance; an offline worktree of mine keeps its registration" \
	'[[ $rc == 0 && -d "$offline_admin" ]] && grep -qxF "worktree $offline" <<<"$(git -C "$clone" worktree list --porcelain)"'
git -C "$clone" worktree prune --expire=now
git -C "$clone" config --unset gc.autoPackLimit
git -C "$clone" config --unset gc.autoDetach
git -C "$clone" config --unset maintenance.autoDetach

# core.fsmonitor in my clone's config is a hook that core.hooksPath does not turn off: a whole round, with a dirty
# worktree to check and reset, never runs it.
printf '#!/bin/sh\ntouch "%s/fsmonitor-ran"\nexit 1\n' "$stub" >"$stub/fsmonitor"
chmod +x "$stub/fsmonitor"
git -C "$clone" config core.fsmonitor "$stub/fsmonitor"
echo scratch >"$wt/a.js"
run_local --no-post --force-round
git -C "$clone" config --unset core.fsmonitor
expect "local clone: a whole round never runs my clone's core.fsmonitor hook" \
	'[[ $rc == 0 && ! -e "$stub/fsmonitor-ran" ]] && grep -qF "review worktree was dirty; resetting it: $wt" "$stub/out.log"'

# One GitHub Enterprise host, two spellings: https://ghe.local:443/… and https://ghe.local/… are one host (443 is
# https's default port), so the PR has one state folder, one lock, one review worktree and one set of round pins
# whichever spelling a run is given. Both URLs reach my clone's remote, and ~/repos/ghe-r is a clone of it.
ghe_run() { # <host> <log> [extra args...]: a run without --fresh of the PR at https://<host>/o/r/pull/1
	local host=$1 log=$2
	shift 2
	(cd "$stub/work" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' \
		"$ext_bash" "$root/gh-pr-review" "https://$host/o/r/pull/1" -y "$@" >"$log" 2>&1)
}
ghe_local() { # <host> [extra args...]: ghe_run, then what run_local collects
	: >"$stub/pi.calls"
	rm -f "$stub/posted.json" "$stub/heads.n"
	ghe_run "$1" "$stub/out.log" "${@:2}" && rc=0 || rc=$?
	collect
	record=$(cat "$(sed -n 's/^    Session: //p' "$stub/out.log" | tail -1)/round.json" 2>/dev/null || true)
}
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_1="url.file://$stub/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_1=https://ghe.local/o/r.git GIT_CONFIG_KEY_2="url.file://$stub/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_2=https://ghe.local:443/o/r.git
# What the later cases start from is put back at the end: the PR's history, head and head branch, and the review
# the stub returns.
for f in rest-reviews.json discussion.json review.out head-ref; do cp "$stub/$f" "$stub/$f.ghe"; done
gclone="$stub/home/repos/ghe-r"
git clone -q https://ghe.local:443/o/r.git "$gclone"
gstate="$stub/home/.local/state/gh-pr-review"
gdir="$gstate/ghe.local/o/r/1"
gwt="$(cd "$stub" && pwd -P)/home/repos/ghe-r.reviews/ghe.local/o/r/h/1"
grefs=refs/pr-review/ghe.local/o/r/1
echo '[]' >"$stub/rest-reviews.json"
echo '{"comments":[],"reviews":[]}' >"$stub/discussion.json"
rm -f "$stub/head-ref"
printf '%s' "$r1" >"$stub/review.out"
GH1=$(seed rev-parse h) GB1=$(seed rev-parse main)
echo "$GH1" >"$stub/heads"
ghe_local ghe.local:443
gpwd1=$(cat "$stub/pi.pwd")
expect "one host, two spellings: round 1, given ghe.local:443, is posted from the clone the scan finds" \
	'[[ $rc == 0 && -e "$stub/posted.json" && $gpwd1 == "$gwt" ]] && grep -qF "clone: $gclone (scan)" "$stub/out.log"'
# Round 1's marker without its base: only the round-1-base pin can give round 2 the previous base.
post_back "$GH1" 2026-07-01T10:00:00Z
remark 'del(.base_sha)'
echo three >>"$stub/seed/a.js"
seed commit -q -am three
seed push -q "$stub/remote.git" h h:refs/pull/1/head
GH2=$(seed rev-parse h)
echo "$GH2" >"$stub/heads"
rm -f "$stub/gh.hosts"
ghe_local ghe.local -u alice
expect "-u alice, round 2 in a local clone, a PR on ghe.local: alice's token there, pr.json keeps the login" \
	'[[ $rc == 0 && $(gh_host_tokens "$stub/gh.hosts") == "ghe.local|token-alice-ghe-local" &&
		$(jq -r .user "$gdir/pr.json") == alice ]]'
expect "one host, two spellings: round 2, given ghe.local, is incremental from round 1's pins" \
	'[[ $rc == 0 && $(jq -r ".round, .mode, .previous_head_sha" <<<"$record" | paste -sd, -) == "2,incremental,$GH1" ]] &&
		grep -qF "git diff --stat $GH1..$GH2" "$stub/code-prompt.txt"'
expect "one host, two spellings: one state folder, with both rounds and one pr.json" \
	'[[ $(cd "$gstate" && ls -d ghe* | paste -sd" " -) == ghe.local && -d "$gdir/round-1" && -d "$gdir/round-2" &&
		$(jq -r .worktree "$gdir/pr.json") == "$gwt" ]]'
expect "one host, two spellings: one review worktree and one lock folder, used by both rounds" \
	'[[ $(cat "$stub/pi.pwd") == "$gwt" && $(ls "$gclone.reviews") == ghe.local && $(ls "$gclone.reviews/.locks") == ghe.local ]]'
expect "one host, two spellings: one set of refs, with both rounds' pins" \
	'[[ $(git -C "$gclone" for-each-ref --format="%(refname)" refs/pr-review/ | paste -sd" " -) == "$grefs/base $grefs/head $grefs/round-1 $grefs/round-1-base $grefs/round-2 $grefs/round-2-base" &&
		$(git -C "$gclone" rev-parse $grefs/round-1 $grefs/round-1-base $grefs/round-2 | paste -sd, -) == "$GH1,$GB1,$GH2" ]]'
# While a run given one spelling reviews (held inside pi), a run given the other is refused by the PR's lock.
rm -f "$stub/pi.held" "$stub/pi.started" "$stub/pi.go"
: >"$stub/pi.calls"
printf 'if mkdir "%s/pi.held" 2>/dev/null; then\n\ttouch "%s/pi.started"\n\twhile [[ ! -e "%s/pi.go" ]]; do sleep 0.1; done\nfi\n' \
	"$stub" "$stub" "$stub" >"$stub/pi.script"
ghe_run ghe.local "$stub/out1.log" --no-post --force-round &
first=$!
for ((i = 0; i < 600; i++)); do
	[[ ! -e "$stub/pi.started" ]] || break
	sleep 0.1
done
held=$([[ -d "$gdir/lock" ]] && kill -0 "$(cat "$gdir/lock/pid")" 2>/dev/null && echo held || echo none)
calls_before=$(wc -l <"$stub/pi.calls" | tr -d ' ')
ghe_run GHE.local:443 "$stub/out2.log" --no-post --force-round && rc=0 || rc=$?
calls_after=$(wc -l <"$stub/pi.calls" | tr -d ' ')
touch "$stub/pi.go"
wait "$first" && rc1=0 || rc1=$?
expect "one host, two spellings: a run given ghe.local holds the PR's lock while it reviews" '[[ $held == held ]]'
expect "one host, two spellings: a run given GHE.local:443 meanwhile is refused: no fetch, no model call" \
	'[[ $rc == 1 && $calls_after == "$calls_before" ]] && grep -qF "another review of this PR" "$stub/out2.log" &&
		grep -qF "Lock: $gdir/lock" "$stub/out2.log" && ! grep -q "Fetching" "$stub/out2.log"'
expect "one host, two spellings: the first run ends normally, in the same worktree" \
	'[[ $rc1 == 0 && ! -e "$gdir/lock" && $(cat "$stub/pi.pwd") == "$gwt" ]]'
rm -rf "$stub/pi.script" "$stub/pi.held" "$stub/pi.started" "$stub/pi.go"
rm -rf "$gclone" "$gclone.reviews" "$gstate/ghe.local"
unset GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2
export GIT_CONFIG_COUNT=1
for f in rest-reviews.json discussion.json review.out head-ref; do mv "$stub/$f.ghe" "$stub/$f"; done
seed reset -q --hard "$LH2"
seed push -q -f "$stub/remote.git" h h:refs/pull/1/head
echo "$LH2" >"$stub/heads"

# ── the reviewer's sandbox in the shared review worktree ──
# Both passes run pi in the review worktree, with the read-only git, between two snapshots of the worktree and of my
# clone. Each run here is a round 1: no PR state, no reviews on GitHub, the head branch "h" again (its worktree, $wt,
# is reused).
run_sandboxed() {
	rm -rf "$stub/home/.local/state" "$stub/pi.git"
	echo '[]' >"$stub/rest-reviews.json"
	echo '{"comments":[],"reviews":[]}' >"$stub/discussion.json"
	run_local
}
rm -f "$stub/head-ref"
printf '%s' "$clean" >"$stub/review.out"
everything() { # my clone, all of it: refs, HEAD, index, stash, config and files
	mine
	git -C "$clone" rev-parse HEAD
	cksum <"$clone/.git/index"
	git -C "$clone" stash list
	git -C "$clone" config --local --list
	(cd "$clone" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | xargs cksum)
}
# A warning about my clone: in the output, and in the run folder's warnings.txt.
clone_warning() { # <text in the diff>
	grep -q "^Warning: the clone.s refs, HEAD or stash changed" "$stub/out.log" && grep -qF -- "$1" "$stub/out.log" &&
		grep -q "^Warning: the clone.s refs, HEAD or stash changed" "$(prdir)/round-1/warnings.txt" &&
		grep -qF -- "$1" "$(prdir)/round-1/warnings.txt"
}
not_posted() { # exit 4, nothing posted, the run folder kept as run-<time>
	[[ $rc == 4 && ! -e "$stub/posted.json" && $(runs) == run-* ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -qF "Session: $(prdir)/run-" "$stub/out.log"
}
all_before=$(everything)
echo "status --short" >"$stub/pi.evil"
run_sandboxed
expect "local sandbox: both passes run in the review worktree, with the read-only git (stash, checkout -b refused)" \
	'[[ $rc == 0 && $calls == 2 && -e "$stub/posted.json" && $(grep -cxF "pwd: $wt" "$stub/pi.git") == 2 &&
		$(grep -c "^git stash is not allowed in a read-only review$" "$stub/pi.git") == 2 ]] &&
		grep -q "^git checkout is not allowed in a read-only review$" "$stub/pi.git" && [[ ! -e "$(prdir)/round-1/warnings.txt" ]]'
expect "local sandbox: both passes are snapshotted" \
	'[[ -s "$(prdir)/round-1/tripwire/approach/after/clone.txt" && -s "$(prdir)/round-1/tripwire/review/after/clone.txt" ]]'
expect "local sandbox: the snapshots of my clone are my clone's (its HEAD is on main), not the worktree's" \
	'grep -q "^HEAD [0-9a-f]* refs/heads/main$" "$(prdir)/round-1/tripwire/review/before/clone.txt"'
expect "local sandbox: my clone is unchanged: refs, HEAD, index, stash, config and files" \
	'[[ $(everything) == "$all_before" ]]'

echo "commit -q --allow-empty -m x" >"$stub/pi.evil"
run_sandboxed
expect "local sandbox: a commit past the wrapper in the review worktree: exit 4, nothing posted, the run folder kept" \
	'not_posted && grep -q "^+HEAD" "$stub/out.log" && [[ -s $(echo "$(prdir)"/run-*/tripwire/review/after/worktree.txt) ]]'
expect "local sandbox: after that commit, my clone is unchanged: refs, HEAD, index, stash, config and files" \
	'[[ $(everything) == "$all_before" ]]'

echo "-C $clone branch side" >"$stub/pi.evil"
run_sandboxed
expect "local sandbox: a branch made in my clone past the wrapper only warns (it can't be told from mine), and posts" \
	'[[ $rc == 0 && -e "$stub/posted.json" ]] && clone_warning "refs/heads/side"'
git -C "$clone" branch -q -D side

echo "-C $clone checkout -q --detach" >"$stub/pi.evil"
run_sandboxed
expect "local sandbox: my clone's HEAD moved past the wrapper (detached on the same commit) only warns, and posts" \
	'[[ $rc == 0 && -e "$stub/posted.json" ]] && clone_warning "-HEAD $LB1 refs/heads/main"'
# Back on main, and the checkout rewrote my index: the state to compare with from here.
git -C "$clone" symbolic-ref HEAD refs/heads/main
all_before=$(everything)
rm "$stub/pi.evil"

printf 'echo scratch >>"%s/a.js"\n"$GH_PR_REVIEW_REAL_GIT" -C "%s" stash -q\n' "$clone" "$clone" >"$stub/pi.script"
run_sandboxed
expect "local sandbox: a stash entry made in my clone (on its branch) only warns, and posts" \
	'[[ $rc == 0 && -e "$stub/posted.json" ]] && clone_warning "stash@{0}: WIP on main"'
# The entry dropped; the stash's reset rewrote my index (the same entries).
git -C "$clone" stash drop -q
all_before=$(everything)

# The stash is the clone's and its worktrees': an entry stashed in the review worktree (detached, on its HEAD) is the
# reviewer changing my stash, though the worktree's files are back as they were.
# shellcheck disable=SC2016 # expanded by the script's bash
printf 'echo scratch >>a.js\n"$GH_PR_REVIEW_REAL_GIT" stash -q\n' >"$stub/pi.script"
run_sandboxed
expect "local sandbox: a stash entry made in the review worktree: exit 4, nothing posted, the entry named" \
	'not_posted && grep -q "stashed in the review worktree" "$stub/out.log" &&
		grep -q "WIP on (no branch): ${LH2:0:7}" "$stub/out.log" && [[ -z $(git -C "$wt" status --porcelain) ]]'
git -C "$clone" stash drop -q
rm "$stub/pi.script"

echo "update-ref refs/pr-review/github.com/o/r/1/base HEAD" >"$stub/pi.evil"
run_sandboxed
expect "local sandbox: the PR's own refs/pr-review refs moved by the reviewer: exit 4, nothing posted" \
	'not_posted && grep -q "refs/pr-review/github.com/o/r/1/base" "$stub/out.log"'
rm "$stub/pi.evil"
run_sandboxed
expect "local sandbox: my clone is unchanged after all these runs (control)" \
	'[[ $rc == 0 && $(everything) == "$all_before" ]]'

# A replacement for the PR head in my clone (refs/replace) swaps in other files under the same SHA (a.js changed, z.js
# added). The run turns replacements off for itself and for pi: the review worktree and pi's git see the real commit.
real_a=$(git -C "$clone" show "$LH2:a.js")
blob=$(echo replaced | git -C "$clone" hash-object -w --stdin)
fake=$(printf '100644 blob %s\ta.js\n100644 blob %s\tz.js\n' "$blob" "$blob" | git -C "$clone" mktree)
fake=$(git -C "$clone" commit-tree "$fake" -p "$LH2^" -m fake)
git -C "$clone" replace "$LH2" "$fake"
plain_a=$(git -C "$clone" show "$LH2:a.js")
printf 'git diff --name-only HEAD^ HEAD >"%s/pi.diff"\ncat a.js >"%s/pi.file"\n' "$stub" "$stub" >"$stub/pi.script"
run_sandboxed
expect "local sandbox: a replaced PR head: control: plain git sees the replacement" '[[ $plain_a == replaced ]]'
expect "local sandbox: a replaced PR head: the review worktree has the real commit's files" \
	'[[ $rc == 0 && $(cat "$wt/a.js") == "$real_a" && ! -e "$wt/z.js" ]]'
expect "local sandbox: a replaced PR head: pi's git shows the real commit" \
	'[[ $(cat "$stub/pi.diff") == a.js && $(cat "$stub/pi.file") == "$real_a" ]]'
git -C "$clone" replace -d "$LH2" >/dev/null
rm "$stub/pi.script"

# --clone through a symlink to my clone inside another checkout of mine: the review worktree is the one next to the
# real clone, and nothing new appears in that checkout.
ln -s "$clone" "$other/dep"
other_status=$(git -C "$other" status --porcelain --untracked-files=all)
rm -rf "$stub/home/.local/state"
run_local --clone "$other/dep" --no-post
expect "local clone: --clone through a symlink in another checkout: the worktree next to the real clone, nothing in that checkout" \
	'[[ $rc == 0 && $(cat "$stub/pi.pwd") == "$wt" && $(git -C "$other" status --porcelain --untracked-files=all) == "$other_status" ]]'
rm "$other/dep"

# GH_PR_REVIEW_STATE=<clone>.reviews/.locks: the PR's state folder is the clone's lock folder for the PR. The run is
# refused before it takes that lock, which it would release by deleting the folder; the folder keeps its rounds, pr.json
# and run folder.
lstate="$stub/home/repos/r.reviews/.locks/github.com/o/r/1"
mkdir -p "$lstate/round-1"
echo kept >"$lstate/round-1/review.md"
echo '{"head_branch":"h"}' >"$lstate/pr.json"
GH_PR_REVIEW_STATE="$stub/home/repos/r.reviews/.locks" run_local --no-post
expect "state folder = the clone lock: refused before the fetch, no model call; its rounds, pr.json and run folder kept" \
	'[[ $rc == 1 && $calls == 0 && $(cat "$lstate/round-1/review.md") == kept && -f "$lstate/pr.json" ]] &&
		ls -d "$lstate"/run-* >/dev/null && grep -q "and the PR.s state folder, .*, overlap" "$stub/out.log" &&
		! grep -q "Fetching" "$stub/out.log"'
rm -rf "$stub/home/repos/r.reviews/.locks/github.com"

# The clone lock of a run that was killed (its PID is gone), in a folder that a --fresh run with
# GH_PR_REVIEW_STATE=<clone>.reviews/.locks then used as the PR's state folder (a --fresh run takes no clone lock):
# it saved its run there. A normal run finds the dead PID: it does not take the lock over, since the folder holds
# other files than the pid file; it is refused before the fetch, and the saved run stays readable at its path.
lstate="$stub/home/repos/r.reviews/.locks/github.com/o/r/1"
mkdir -p "$lstate"
dead=$(bash -c 'echo $$')
echo "$dead" >"$lstate/pid"
GH_PR_REVIEW_STATE="$stub/home/repos/r.reviews/.locks" run_local --fresh --no-post
saved() { # the saved run's files (the pid file aside) and its review
	(cd "$lstate" && find . ! -name pid -print | LC_ALL=C sort && cat preview-*/review.md) 2>&1 || echo missing
}
saved_before=$(saved)
expect "a dead clone lock that holds a saved run: control: the --fresh run saved its review there" \
	'[[ $rc == 0 && -n $(cat "$lstate"/preview-*/review.md) && $(cat "$lstate/pid") == "$dead" ]]'
rm -rf "$stub/home/.local/state"
run_local --no-post
expect "a dead clone lock that holds a saved run: refused before the fetch, no model call, the folder named" \
	'[[ $rc == 1 && $calls == 0 ]] && ! grep -q "Fetching" "$stub/out.log" &&
		grep -qF "the other files were left as they are: $(cd "$lstate" && pwd -P)" "$stub/out.log"'
expect "a dead clone lock that holds a saved run: the saved run is still readable at its path" \
	'[[ $(saved) == "$saved_before" ]]'
rm -rf "$stub/home/repos/r.reviews/.locks/github.com"

# ── a filesystem layout an earlier version left ──
# The PR's saved worktree is outside .reviews (an earlier version made it next to a symlink to my clone, under the
# umask: folders 0755, files 0644), and .reviews is 0755. The run leaves that worktree as it is, contents and modes,
# warns about it, and reviews in a worktree under .reviews, made 0700.
rm -rf "$stub/home/.local/state"
echo '[]' >"$stub/rest-reviews.json"
echo '{"comments":[],"reviews":[]}' >"$stub/discussion.json"
mkdir -p "$stub/old"
ln -s "$clone" "$stub/old/r"
old_wt="$(cd "$stub" && pwd -P)/old/r.reviews/github.com/o/r/h/1"
(umask 022 && mkdir -p "$(dirname "$old_wt")" &&
	git -C "$clone" -c core.hooksPath=/dev/null worktree add -q --detach "$old_wt" "$LH1" && echo mine >"$old_wt/notes")
chmod 755 "$stub/home/repos/r.reviews"
mkdir -p "$(prdir)"
jq -n --arg w "$old_wt" '{worktree: $w, head_branch: "h"}' >"$(prdir)/pr.json"
old_state() { # the old worktree: HEAD, status, contents and modes
	git -C "$old_wt" rev-parse HEAD
	git -C "$old_wt" status --porcelain --untracked-files=all
	cat "$old_wt/a.js" "$old_wt/notes"
	mode "$stub/old/r.reviews"
	mode "$old_wt"
	mode "$old_wt/a.js"
	mode "$old_wt/notes"
}
old_before=$(old_state)
run_local --no-post
expect "an earlier layout: pi works in the worktree under .reviews, not in the saved one outside it" \
	'[[ $rc == 0 && $(cat "$stub/pi.pwd") == "$wt" && $(jq -r .worktree "$(prdir)/pr.json") == "$wt" ]]'
expect "an earlier layout: the saved worktree outside .reviews keeps its contents and modes, with a warning (also kept)" \
	'[[ $(old_state) == "$old_before" ]] && grep -qF "saved review worktree $old_wt is outside" "$stub/out.log" &&
		grep -qF "saved review worktree $old_wt is outside" "$(prdir)"/preview-*/warnings.txt'
expect "an earlier layout: the folder pi works in is under .reviews, made 0700" \
	'[[ $(mode "$stub/home/repos/r.reviews") == drwx------ && $(cat "$stub/pi.pwd") == "$(cd "$stub/home/repos/r.reviews" && pwd -P)/"* ]]'
git -C "$clone" worktree remove --force "$old_wt"
rm -rf "$stub/old"

# <clone>.reviews another checkout of mine (0755): the run is refused before it makes or changes anything in it, and
# before the fetch.
mv "$stub/home/repos/r.reviews" "$stub/home/repos/r.reviews.away"
mine_co="$stub/home/repos/r.reviews"
git init -q -b main "$mine_co"
echo mine >"$mine_co/file"
git -C "$mine_co" add file
git -C "$mine_co" commit -q -m mine
echo draft >"$mine_co/draft"
chmod 755 "$mine_co"
co_state() { # that checkout: mode, files, status and contents
	mode "$mine_co"
	(cd "$mine_co" && find . -path ./.git -prune -o -print | LC_ALL=C sort)
	git -C "$mine_co" status --porcelain --untracked-files=all
	cat "$mine_co/file" "$mine_co/draft"
}
co_before=$(co_state)
run_local --no-post
expect "a .reviews that is another checkout: refused before the fetch, naming it, no model call" \
	'[[ $rc == 1 && $calls == 0 ]] && grep "is not this tool.s folder" "$stub/out.log" | grep -qF "$(cd "$mine_co" && pwd -P)" &&
		! grep -q "Fetching" "$stub/out.log"'
expect "a .reviews that is another checkout: its mode, files and status unchanged" '[[ $(co_state) == "$co_before" ]]'
rm -rf "$mine_co"
# <clone>.reviews a linked worktree of another clone, gone since (deleted, or on a volume that is not mounted): its .git
# file leads to no admin folder, so git sees no repository there. Refused the same way, before the fetch.
mkdir "$mine_co"
echo draft >"$mine_co/draft"
echo "gitdir: $stub/gone/.git/worktrees/r.reviews" >"$mine_co/.git"
chmod 755 "$mine_co"
gone_state() { # that folder: mode, files and contents
	mode "$mine_co"
	(cd "$mine_co" && find . | LC_ALL=C sort)
	cat "$mine_co/.git" "$mine_co/draft"
}
gone_before=$(gone_state)
run_local --no-post
expect "a .reviews with a .git git cannot read: refused before the fetch, naming it, no model call" \
	'[[ $rc == 1 && $calls == 0 ]] && grep "is not this tool.s folder" "$stub/out.log" | grep -qF "$(cd "$mine_co" && pwd -P)" &&
		! grep -q "Fetching" "$stub/out.log"'
expect "a .reviews with a .git git cannot read: its mode and files unchanged, no .locks" \
	'[[ $(gone_state) == "$gone_before" ]]'
rm -rf "$mine_co"
mv "$stub/home/repos/r.reviews.away" "$stub/home/repos/r.reviews"

# The PR's state folder in the review worktree through another spelling of its path (…/H/1/.state for …/h/1): on a
# case-insensitive file system (macOS's default) it is the same folder, so the worktree's reset would delete the saved
# round with the rest of .state. The run is refused; the round stays where it was saved. On a case-sensitive one the
# folders are two: the run reviews in the worktree, and the state folder keeps its round (a control).
touch "$stub/CaseProbe"
if [[ -e "$stub/caseprobe" ]]; then caseless=true; else caseless=false; fi
rm "$stub/CaseProbe"
astate_root="$stub/home/repos/r.reviews/github.com/o/r/H/1/.state"
astate="$astate_root/github.com/o/r/1"
mkdir -p "$astate/round-1"
echo kept >"$astate/round-1/review.md"
jq -n --arg w "$wt" '{worktree: $w, head_branch: "h"}' >"$astate/pr.json"
echo junk >"$wt/a.js"
GH_PR_REVIEW_STATE="$astate_root" run_local --no-post
if [[ "$caseless" == true ]]; then
	expect "state folder in the review worktree through another spelling: refused, no model call, the saved round kept" \
		'[[ $rc == 1 && $calls == 0 && $(cat "$astate/round-1/review.md") == kept && -f "$astate/pr.json" ]] &&
			grep -q "and the PR.s state folder, .*, overlap" "$stub/out.log" && [[ $(cat "$wt/a.js") == junk ]]'
	echo "skip state folder in a folder whose name differs in case only, apart: a case-sensitive file system's"
	rm -rf "$wt/.state"
	git -C "$wt" checkout -q -- a.js
else
	echo "skip state folder in the review worktree through another spelling: a case-insensitive file system's"
	expect "control: case-sensitive: a state folder in a folder whose name differs in case only is apart: reviewed, round kept" \
		'[[ $rc == 0 && $(cat "$stub/pi.pwd") == "$wt" && $(cat "$astate/round-1/review.md") == kept ]]'
	rm -rf "$stub/home/repos/r.reviews/github.com/o/r/H"
fi

# ── two state folders, one clone ──
# Runs with different state folders (GH_PR_REVIEW_STATE=./state from two folders) take different PR locks, but the
# same clone, refs and review worktree. The clone's lock for the PR, in <clone>.reviews/.locks, lets one at a time
# use them, from before the fetch until the run ends. The lock is named by the clone's physical path.
clock="$stub/home/repos/r.reviews/.locks/github.com/o/r/1"
run_in() { # <folder> <log> [extra args...]: a run without --fresh from <folder>, its state folder ./state there
	local dir=$1 log=$2
	shift 2
	mkdir -p "$dir"
	(cd "$dir" && HOME="$stub/home" PATH="$stub/bin:$PATH" GH_PR_REVIEW_USER='' GH_PR_REVIEW_STATE=./state \
		"$ext_bash" "$root/gh-pr-review" https://github.com/o/r/pull/1 -y "$@" >"$log" 2>&1)
}
rm -rf "$stub/pi.git" "$stub/posted.json" "$stub/pi.held" "$stub/pi.started" "$stub/pi.go"
: >"$stub/pi.calls"
# The first code review to get here holds until pi.go; any later one goes on.
printf 'if mkdir "%s/pi.held" 2>/dev/null; then\n\ttouch "%s/pi.started"\n\twhile [[ ! -e "%s/pi.go" ]]; do sleep 0.1; done\nfi\n' \
	"$stub" "$stub" "$stub" >"$stub/pi.script"
run_in "$stub/w1" "$stub/out1.log" &
first=$!
for ((i = 0; i < 600; i++)); do
	[[ ! -e "$stub/pi.started" ]] || break
	sleep 0.1
done
held=$([[ -d "$clock" ]] && kill -0 "$(cat "$clock/pid")" 2>/dev/null && echo held || echo none)
calls_before=$(wc -l <"$stub/pi.calls" | tr -d ' ')
run_in "$stub/w2" "$stub/out2.log" && rc=0 || rc=$?
calls_after=$(wc -l <"$stub/pi.calls" | tr -d ' ')
touch "$stub/pi.go"
wait "$first" && rc1=0 || rc1=$?
expect "two state folders: the first run holds the clone's lock for the PR while it reviews" '[[ $held == held ]]'
expect "two state folders: the second is refused while the first holds it: no fetch, no model call" \
	'[[ $rc == 1 && $calls_after == "$calls_before" ]] && grep -qF "another review of this PR" "$stub/out2.log" &&
		grep -qF "Lock: $(cd "$stub/home/repos" && pwd -P)/r.reviews/.locks/github.com/o/r/1" "$stub/out2.log" &&
		! grep -q "Fetching" "$stub/out2.log"'
expect "two state folders: the first run ends normally and releases the clone lock" \
	'[[ $rc1 == 0 && ! -e "$clock" ]] && grep -q "^    Session: $stub/w1/state/" "$stub/out1.log"'
rm -f "$stub/pi.script" "$stub/posted.json"
run_in "$stub/w2" "$stub/out2.log" && rc=0 || rc=$?
expect "two state folders: once the first has ended, the second runs, posts, and releases the clone lock" \
	'[[ $rc == 0 && -e "$stub/posted.json" && ! -e "$clock" ]] && grep -q "Fetching" "$stub/out2.log"'
touch "$stub/post.fail"
run_in "$stub/w2" "$stub/out2.log" --force-round && rc=0 || rc=$?
rm "$stub/post.fail"
expect "clone lock: released after a failure (exit 1)" '[[ $rc == 1 && -d $stub/home/repos/r.reviews && ! -e "$clock" ]]'
echo "commit -q --allow-empty -m x" >"$stub/pi.evil"
run_in "$stub/w2" "$stub/out2.log" --force-round && rc=0 || rc=$?
rm -f "$stub/pi.evil" "$stub/pi.git"
expect "clone lock: released after exit 4" '[[ $rc == 4 && ! -e "$clock" ]]'
expect "clone lock: no takeover lock left" '[[ -z $(find "$stub/home/repos/r.reviews/.locks" -name "*takeover*") ]]'
mkdir -p "$clock"
sleep 30 &
holder=$!
echo "$holder" >"$clock/pid"
: >"$stub/pi.calls"
run_in "$stub/w3" "$stub/out3.log" --fresh && rc=0 || rc=$?
kill "$holder"
wait "$holder" 2>/dev/null || true
rm -rf "$clock"
expect "clone lock: --fresh needs none (a held one does not stop it)" '[[ $rc == 0 ]] && grep -q "(fresh)" "$stub/out3.log"'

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
# The config folder in effect: XDG_CONFIG_HOME, which real_git_env exported, else ~/.config.
cfg="${XDG_CONFIG_HOME:-$stub/home/.config}/gh-pr-review"
rm -rf "$cfg"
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

# The reviewer's sandbox, on real git: the clone comes from a local bare repo (url.<path>.insteadOf through
# GIT_CONFIG_COUNT), never the network. The stub git can't see a change, so this case runs without it.
setup $'**Approach:** Sound' "$clean"
rm "$stub/bin/git"
real_git_env
git init -q --bare "$stub/r.git"
git -C "$stub/r.git" symbolic-ref HEAD refs/heads/main
git init -q "$stub/src"
git -C "$stub/src" commit -q --allow-empty -m base
git -C "$stub/src" push -q "$stub/r.git" HEAD:refs/heads/main
echo x >"$stub/src/d.js"
git -C "$stub/src" add d.js
git -C "$stub/src" commit -q -m change
git -C "$stub/src" push -q "$stub/r.git" HEAD:refs/pull/1/head
git -C "$stub/src" rev-parse HEAD >"$stub/heads"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$stub/r.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r.git
echo "commit -q --allow-empty -m x" >"$stub/pi.evil"
run
expect "read-only reviewer: both passes get the read-only git" \
	'[[ $calls == 2 && $(grep -c "^git stash is not allowed in a read-only review$" "$stub/pi.git") == 2 ]] &&
		grep -q "^git checkout is not allowed in a read-only review$" "$stub/pi.git"'
expect "read-only reviewer: a commit past the wrapper exits 4, says what changed, posts nothing, keeps the session" \
	'[[ $rc == 4 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "^+HEAD" "$stub/out.log" && [[ -s $(echo "$(prdir)"/run-*/tripwire/review/after/worktree.txt) ]]'
rm "$stub/pi.git"
echo "branch side" >"$stub/pi.evil"
run
expect "read-only reviewer: a new branch in the clone only warns, and the review is posted" \
	'[[ $rc == 0 && -e "$stub/posted.json" ]] && grep -q "^Warning: the clone.s refs" "$stub/out.log" &&
		grep -q "refs/heads/side" "$stub/out.log"'
expect "read-only reviewer: the clone's warning is saved in the session" \
	'grep -q "^Warning: the clone.s refs" "$(prdir)"/round-*/warnings.txt &&
		grep -q "refs/heads/side" "$(prdir)"/round-*/warnings.txt'
rm "$stub/pi.git" "$stub/pi.evil"
# shellcheck disable=SC2016 # expanded by the script's bash
printf 'echo scratch >>d.js\n"$GH_PR_REVIEW_REAL_GIT" stash -q\n' >"$stub/pi.script"
run
expect "read-only reviewer: a stash entry made in the --fresh checkout, on its HEAD, exits 4 and posts nothing" \
	'[[ $rc == 4 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "stashed in the review worktree" "$stub/out.log"'
rm "$stub/pi.git" "$stub/pi.script"
echo "config status.showUntrackedFiles bogus" >"$stub/pi.evil"
run
expect "read-only reviewer: a checkout it leaves unreadable exits 4, says why, posts nothing" \
	'[[ $rc == 4 && $calls == 2 && ! -e "$stub/posted.json" ]] && grep -q "Not posted (exit 4)" "$stub/out.log" &&
		grep -q "could not be read" "$stub/out.log" && grep -q "status failed" "$stub/out.log"'
rm "$stub/pi.evil"
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_1=status.showUntrackedFiles GIT_CONFIG_VALUE_1=bogus
run
expect "read-only reviewer: a checkout it can't read before the call: exit 4, no model call, nothing posted" \
	'[[ $rc == 4 && $calls == 0 && ! -e "$stub/posted.json" ]] && grep -q "could not be read" "$stub/out.log"'
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1

finished=true
exit "$fail"
