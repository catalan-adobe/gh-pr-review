#!/usr/bin/env bash
# Runs the whole gh-pr-review script with stub git, gh and pi, and checks the orchestration:
# how many model calls run, what the code review gets, and what is posted.
# Conditions are single-quoted on purpose: expect() evals them after each run sets rc, calls, body and flag.
# GH_PR_REVIEW_TEST_BASH: the bash that runs the extension (default: bash from PATH): a command name, or a path,
# relative to the folder the tests start in, e.g. GH_PR_REVIEW_TEST_BASH=/bin/bash bash tests/flow.sh runs it under
# macOS bash 3.2.
# shellcheck disable=SC2016,SC2034,SC2329 # SC2329: helpers such as no_session run inside expect's eval
set -euo pipefail

flow_groups=(smoke auth review loop rounds worktree doctor sandbox merge)
flow_usage() {
	printf 'Usage: bash tests/flow.sh [--help | --list | <group>]\n'
	printf 'With no arguments, run all groups. Groups: %s\n' "${flow_groups[*]}"
}

if [[ $# == 0 ]]; then
	# Each group gets its own shell: changes to fixture state, PATH, HOME and Git config do not leak into other groups.
	# Invoke Bash rather than putting the group's code in an if/||, which would suppress its errexit.
	fail=0
	for group in "${flow_groups[@]}"; do
		"$BASH" "$0" "$group" || fail=1
	done
	exit "$fail"
fi
if [[ $# != 1 ]]; then
	flow_usage >&2
	exit 2
fi
case "$1" in
--help | -h)
	flow_usage
	exit 0
	;;
--list)
	printf '%s\n' "${flow_groups[@]}"
	exit 0
	;;
esac
flow_group=
for group in "${flow_groups[@]}"; do
	if [[ $1 == "$group" ]]; then
		flow_group=$group
		break
	fi
done
if [[ -z $flow_group ]]; then
	printf 'Unknown flow group: %s\n' "$1" >&2
	flow_usage >&2
	exit 2
fi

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
unset GH_PR_REVIEW_MODEL GH_PR_REVIEW_PI_EXTENSION GH_PR_REVIEW_JOB_ID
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
# The merge gate's notice, a PR comment: its request in notice.json (notice.fail: GitHub refuses it).
*"--method POST repos/o/r/issues/1/comments"*)
	cat >"$stub/notice.json"
	[[ -f "$stub/notice.fail" ]] && exit 1
	echo '{"html_url":"https://github.com/o/r/pull/1#issuecomment-9"}' ;;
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
# comments.fail: how many reads of the comments fail from now on; comments.partial: each read prints the comments, then
# fails, as a read that stops part way through the pages; comments.next: the comments from the next read on, once one
# read the ones before (a comment posted between two reads).
*issues/1/comments*)
	n=\$(cat "$stub/comments.fail" 2>/dev/null || echo 0)
	[[ "\$n" -gt 0 ]] && { echo "\$((n - 1))" >"$stub/comments.fail"; exit 1; }
	cat "$stub/rest-comments.json"
	[[ ! -f "$stub/comments.next" ]] || mv "$stub/comments.next" "$stub/rest-comments.json"
	[[ ! -f "$stub/comments.partial" ]] || exit 1 ;;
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
# The merge gate's read: line N of merge.answers answers the Nth read (its last line after that), each a
# MERGE_GATE_QUERY answer; without the file, a PR GitHub can merge (CLEAN). Each read is logged in merge.calls.
*graphql*mergeStateStatus*)
	echo read >>"$stub/merge.calls"
	n=\$(wc -l <"$stub/merge.calls" | tr -d ' ')
	a=\$(sed -n "\${n}p" "$stub/merge.answers" 2>/dev/null)
	[[ -n "\$a" ]] || a=\$(tail -1 "$stub/merge.answers" 2>/dev/null)
	[[ -n "\$a" ]] || a='{"data":{"repository":{"mergeCommitAllowed":true,"squashMergeAllowed":true,"rebaseMergeAllowed":true,"pullRequest":{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","canBeRebased":true,"headRefOid":"head1","headRefName":"h","baseRefName":"main","author":{"login":"bob"}}}}}'
	[[ "\$a" != fail ]] || exit 1
	printf '%s\n' "\$a" ;;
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
	# author: the PR's author, bob unless it says otherwise.
	who=\$(cat "$stub/author" 2>/dev/null || echo bob)
	echo '{"title":"T","body":"B","headRefName":"'"\$ref"'","baseRefName":"main","author":{"login":"'"\$who"'"},"additions":1,"deletions":0,"changedFiles":1,"headRefOid":"'"\$head"'"}' ;;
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
		"$stub/git.calls" "$stub/git.env" "$stub/clone.args" "$stub/post.token" "$stub/pi.models.calls" \
		"$stub/merge.calls" "$stub/notice.json"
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

post_back() { # <commit> <date>: the body just posted, as a submitted review in the REST reviews and the discussion
	jq -c --arg body "$body" --arg c "$1" --arg d "$2" '. + [{id: (length + 1), user: {login: "me", type: "User"},
		state: "COMMENTED", commit_id: $c, submitted_at: $d, body: $body}]' "$stub/rest-reviews.json" >"$stub/r.tmp" &&
		mv "$stub/r.tmp" "$stub/rest-reviews.json"
	jq -c --arg body "$body" --arg d "$2" '.reviews += [{author: {login: "me"}, state: "COMMENTED", submittedAt: $d,
		body: $body}]' "$stub/discussion.json" >"$stub/d.tmp" && mv "$stub/d.tmp" "$stub/discussion.json"
}

remark() { # jq filter on round.json -> the review's marker replaced by it
	jq --arg m "<!-- gh-pr-review:round $(jq -c "$1" <<<"$record") -->" \
		'.[-1].body |= (split("\n") | .[1] = $m | join("\n"))' "$stub/rest-reviews.json" >"$stub/r.json"
	mv "$stub/r.json" "$stub/rest-reviews.json"
}

# Review bodies shared by the later-round and real-Git worktree fixtures.
r1=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **`c.js:9` — data loss.**\n'
r1+=$'#### ⚠️ Important (Should Fix)\n- **`a.js:3` — thing breaks.**\n\n**Ready to merge?** No\n\n'
r1+=$'```json findings\n[{"severity":"important","file":"a.js","line":3,"title":"thing breaks"},'
r1+=$'{"severity":"critical","file":"c.js","line":9,"title":"data loss"}]\n```'
r2=$'### Issues\n#### 🚨 Critical (Must Fix Before Merge)\n- **F2 · `c.js:9`** — still loses data.\n'
r2+=$'#### ⚠️ Important (Should Fix)\n*(none found)*\n#### 💡 Minor (Nice to Have)\n- **`d.js:4`** — typo in a comment.\n\n'
r2+=$'**Ready to merge?** No\n\n```json findings\n[{"id":"F2","status":"open","severity":"critical","file":"c.js","line":9,'
r2+=$'"title":"data loss","in_delta":false,"later":false},{"id":null,"status":"new","severity":"minor","file":"d.js",'
r2+=$'"line":4,"title":"typo in a comment","in_delta":true,"later":false}]\n```'

printf '== flow: %s ==\n' "$flow_group"
# shellcheck source=/dev/null # scenario selected from flow_groups above, and linted separately
source "$root/tests/lib/flow-$flow_group.sh"
finished=true
exit "$fail"
