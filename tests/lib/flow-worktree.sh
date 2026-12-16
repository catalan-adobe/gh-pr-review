#!/usr/bin/env bash
# Real Git: local clones, worktrees, and locks.
# Sourced by tests/flow.sh, which supplies the fixture, helpers and assertion state.
# shellcheck disable=SC2016,SC2034,SC2154,SC2329 # assertions in single quotes; shared fixture and eval helpers

if [ -z "${BASH_VERSION:-}" ] || [ -z "${stubs:-}" ] || [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then
	printf 'Run this scenario through tests/flow.sh.\n' >&2
	# shellcheck disable=SC2317 # return fails when invoked directly, rather than sourced
	return 2 2>/dev/null || exit 2
fi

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
