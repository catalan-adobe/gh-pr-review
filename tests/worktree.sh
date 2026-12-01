#!/usr/bin/env bash
# Checks fetch_pr, branch_slug, review_worktree, mark_round, round_shas and fresh_checkout with real git. No network:
# https://h/o/r.git points at a local bare repo through url.<path>.insteadOf.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
for lib in config state clones worktree delta; do
	# shellcheck source=/dev/null
	source "$root/lib/$lib.sh"
done
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
t=$(cd "$t" && pwd -P)
# Before any git command: none of the caller's repository, index or object-store routing (a hook or a task may export
# them), and git settings from this test only, as tests/flow.sh's real_git_env does. GIT_NO_REPLACE_OBJECTS too: the
# run exports it (git_env_clear), and the replacement cases' control, plain git, must see replacements.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
	GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT \
	"${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}" GIT_NO_REPLACE_OBJECTS
export HOME="$t/home" XDG_STATE_HOME="$t/state" XDG_CONFIG_HOME="$t/config" GIT_CONFIG_GLOBAL="$t/home/.gitconfig"
export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="url.file://$t/remote.git.insteadOf" GIT_CONFIG_VALUE_0=https://h/o/r.git
export GIT_CONFIG_KEY_1="url.file://$t/fork.git.insteadOf" GIT_CONFIG_VALUE_1=https://h/me/r.git
unset GH_PR_REVIEW_STATE GH_USER DELTA_REMOTE
mkdir -p "$HOME"
url=https://h/o/r.git
fail=0

check() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

# ── slugs ──
long=$(printf 'a%.0s' $(seq 200))
check "slug feat/x" "$(branch_slug feat/x)" feat-x
check "slug main" "$(branch_slug main)" main
check "slug 200 characters" "$(branch_slug "$long")" "${long:0:60}"
check "slug cut before a separator" "$(branch_slug "${long:0:59}/b")" "${long:0:59}"
check "slug spaces and unicode" "$(branch_slug 'my branch ünïcode/π')" my-branch-n-code
check "slug runs and edges" "$(branch_slug '--feat//x--y-')" feat-x-y
check "slug no hidden folder" "$(branch_slug ../.x)" x
check "slug empty" "$(branch_slug '///')" pr

# ── PR keys and their ref folders ──
check "pr_key: lowercase host/owner/repo/N" "$(pr_key GitHub.COM Owner Repo 7)" github.com/owner/repo/7
for bad in "h o '' 7" "h o .. 7" "h o r x" "h o/x r 7" "h o 'r r' 7" "'' o r 7"; do
	eval "set -- $bad"
	check "pr_key: refuses $bad" "$(pr_key "$@" 2>/dev/null || echo refused)" refused
done
check "pr_refs: a .github repo" "$(pr_refs github.com/o/.github/7)" refs/pr-review/github.com/o/%2Egithub/7
check "pr_refs: .lock, .. and a port" "$(pr_refs ghe.local:8443/o/a..b.lock/7)" "refs/pr-review/ghe.local%3A8443/o/a.%2Eb%2Elock/7"
check "pr_refs: a trailing dot" "$(pr_refs h/o./r/7)" "refs/pr-review/h/o%2E/r/7"
check "pr_refs: refuses a number only" "$(pr_refs 7 2>/dev/null || echo refused)" refused
set --

# ── a remote with refs/pull/7/head, and my clone ──
seed="$t/seed"
git init -q -b main "$seed"
echo one >"$seed/f"
git -C "$seed" add f
git -C "$seed" commit -q -m one
git -C "$seed" checkout -q -b feat/x
echo two >>"$seed/f"
git -C "$seed" commit -q -am two
git -C "$seed" checkout -q main
git init -q --bare -b main "$t/remote.git"
git -C "$seed" push -q "$t/remote.git" main feat/x feat/x:refs/pull/7/head feat/x:refs/pull/8/head
head1=$(git -C "$seed" rev-parse feat/x)
base1=$(git -C "$seed" rev-parse main)

clone="$t/repos/r"
git clone -q "$url" "$clone"
git -C "$clone" branch -q mine
echo local >"$clone/scratch"
mkdir -p "$clone/.git/hooks"
printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$t" >"$clone/.git/hooks/post-checkout"
chmod +x "$clone/.git/hooks/post-checkout"
snapshot() { # the state of my clone that the review must not change
	git -C "$clone" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/pr-review/' || true
	git -C "$clone" symbolic-ref HEAD
	git -C "$clone" status --porcelain
	git -C "$clone" config --local --list
	git -C "$clone" stash list
	ls "$clone/.git/FETCH_HEAD" 2>/dev/null || true
}
before=$(snapshot)

# ── round 1 ──
PR_STATE_DIR="$t/state/h/o/r/7"
fetch_pr "$clone" "$url" h/o/r/7 main
check "fetch: refs/pr-review/h/o/r/7/head" "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/head)" "$head1"
check "fetch: refs/pr-review/h/o/r/7/base" "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/base)" "$base1"
check "fetch: no tags, no FETCH_HEAD" "$(
	git -C "$clone" tag
	ls "$clone/.git/FETCH_HEAD" 2>/dev/null || true
)" ""
review_worktree "$clone" h/o/r/7 feat/x "$head1" 2>"$t/err"
wt="$t/repos/r.reviews/h/o/r/feat-x/7"
check "round 1: the worktree path" "$WORKTREE_DIR" "$wt"
check "round 1: detached at the PR head" "$(git -C "$wt" rev-parse HEAD) $(git -C "$wt" symbolic-ref -q HEAD || echo detached)" "$head1 detached"
check "round 1: the files are there" "$(cat "$wt/f")" $'one\ntwo'
check "round 1: no warning" "$(cat "$t/err")" ""
check "round 1: my clone is unchanged" "$(snapshot)" "$before"
check "round 1: pr.json" "$(jq -c '[.clone, .worktree, .head_branch, .user]' "$PR_STATE_DIR/pr.json")" \
	"$(jq -nc --arg c "$clone" --arg w "$wt" '[$c, $w, "feat/x", ""]')"
check "round 1: pr.json has the commit the run made the worktree at" "$(jq -r .worktree_sha "$PR_STATE_DIR/pr.json")" "$head1"
check "review_base" "$(review_base "$wt" h/o/r/7)" "$base1"
mark_round "$clone" h/o/r/7 1 "$head1"
check "mark_round: refuses a name for a commit" "$(mark_round "$clone" h/o/r/7 2 HEAD 2>&1 >/dev/null | grep -c 'not a PR key')" 1
check "mark_round: refuses a round that is not a number" "$(mark_round "$clone" h/o/r/7 '../x' "$head1" 2>/dev/null || echo refused)" refused
check "mark_round: round-1" "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/round-1)" "$head1"
check "mark_round: round-1-base" "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/round-1-base)" "$base1"

# ── force-push, round 2 ──
git -C "$seed" commit -q --allow-empty -m main2
git -C "$seed" checkout -q feat/x
git -C "$seed" rebase -q main
git -C "$seed" commit -q --amend -m two-again
git -C "$seed" checkout -q main
git -C "$seed" push -q -f "$t/remote.git" main feat/x:refs/pull/7/head
head2=$(git -C "$seed" rev-parse feat/x)
base2=$(git -C "$seed" rev-parse main)
fetch_pr "$clone" "$url" h/o/r/7 main
git -C "$clone" -c gc.reflogExpire=now -c gc.reflogExpireUnreachable=now gc -q --prune=now
check "force-push: head moved" "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/head)" "$head2"
check "force-push: round-1 keeps the old head" "$(git -C "$clone" rev-parse 'refs/pr-review/h/o/r/7/round-1^{commit}')" "$head1"
check "force-push: round-1-base keeps the old base" "$(git -C "$clone" rev-parse 'refs/pr-review/h/o/r/7/round-1-base^{commit}')" "$base1"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err"
check "round 2: the same folder" "$WORKTREE_DIR" "$wt"
check "round 2: moved to the new head" "$(git -C "$wt" rev-parse HEAD)" "$head2"
check "round 2: no warning" "$(cat "$t/err")" ""
check "round 2: pr.json keeps the commit the run made the worktree at" "$(jq -r .worktree_sha "$PR_STATE_DIR/pr.json")" "$head1"
# A worktree reused that is not the one pr.json names (it names one that is gone): what it was made at is not known.
PR_STATE_DIR="$t/state/h/o/r/7-other"
jq -n --arg h "$head1" --arg w "$t/gone" '{worktree: $w, worktree_sha: $h}' >"$t/pr-other.json"
mkdir -p "$PR_STATE_DIR" && mv "$t/pr-other.json" "$PR_STATE_DIR/pr.json"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err"
check "another worktree reused: pr.json names it, and no longer a commit it was made at" \
	"$WORKTREE_DIR $(jq -r '.worktree + " [" + .worktree_sha + "]"' "$PR_STATE_DIR/pr.json")" "$wt $wt []"
rm -rf "$PR_STATE_DIR"
PR_STATE_DIR="$t/state/h/o/r/7"
mkdir -p "$t/run"
# A record without a base (read back from its Markdown) is full under #9's rule; the round refs make it rebased.
check "force-push: without the refs, no base is full" "$(pick_delta "$wt" "$head1" "" "$head2" "$base2" | jq -r .mode)" full
prev=$(round_shas "$wt" h/o/r/7 1 "$head1" "")
check "round_shas: the refs, the base from round-1-base" "$prev" "$head1"$'\n'"$base1"
check "round_shas: no ref, the record" "$(round_shas "$wt" h/o/r/7 5 "$head2" x)" "$head2"$'\nx'
check "round_shas: a ref that disagrees with the record, the record" "$(round_shas "$wt" h/o/r/7 1 "$head2" x)" "$head2"$'\nx'
check "round_shas: refs that agree with both of the record's SHAs" "$(round_shas "$wt" h/o/r/7 1 "$head1" "$base1")" "$head1"$'\n'"$base1"
# Round 1 deleted and posted again on the same head after a retarget: the pinned base is from the old round.
check "round_shas: a retarget on the same head, the record" "$(round_shas "$wt" h/o/r/7 1 "$head1" "$base2")" "$head1"$'\n'"$base2"
check "round_shas: a round that is not a number, the record" "$(round_shas "$wt" h/o/r/7 '1/../1' "" y)" $'\ny'
delta=$(DELTA_REMOTE=$url pick_delta "$wt" "$(sed -n 1p <<<"$prev")" "$(sed -n 2p <<<"$prev")" "$head2" "$(review_base "$wt" h/o/r/7)")
check "force-push: pick_delta is rebased, not full" "$(jq -r .mode <<<"$delta")" rebased

# The two pins of a round are written together or not at all.
mkdir -p "$clone/.git/refs/pr-review/h/o/r/7"
touch "$clone/.git/refs/pr-review/h/o/r/7/round-1-base.lock"
mark_round "$clone" h/o/r/7 1 "$head2" "$base2" 2>"$t/err" && rc=0 || rc=1
rm "$clone/.git/refs/pr-review/h/o/r/7/round-1-base.lock"
check "mark_round: a failed write leaves the old pair" \
	"$rc $(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/round-1 refs/pr-review/h/o/r/7/round-1-base | paste -sd, -)" "1 $head1,$base1"

# ── a dirty worktree, and a renamed branch ──
echo junk >>"$wt/f"
mkdir -p "$wt/new"
echo x >"$wt/new/untracked"
review_worktree "$clone" h/o/r/7 feat/renamed "$head2" "$t/run/warnings.txt" 2>"$t/err"
check "dirty: reset" "$(git -C "$wt" status --porcelain)" ""
check "dirty: the warning is kept in the run's file too" "$(cat "$t/run/warnings.txt" 2>/dev/null)" "$(cat "$t/err")"
check "dirty: untracked files removed" "$([[ -e "$wt/new" ]] && echo there || echo gone)" gone
check "dirty: a warning that names the folder" "$(grep -c "review worktree was dirty; resetting it: $wt" "$t/err")" 1
check "renamed branch: the worktree from pr.json" "$WORKTREE_DIR" "$wt"
check "renamed branch: pr.json head_branch" "$(PR_STATE_DIR="$PR_STATE_DIR" pr_json_get head_branch)" feat/renamed

# status.showUntrackedFiles=no in my clone's config: an untracked file still makes the worktree dirty, with the warning.
git -C "$clone" config status.showUntrackedFiles no
echo x >"$wt/untracked-only"
review_worktree "$clone" h/o/r/7 feat/renamed "$head2" "$t/run/warnings-untracked.txt" 2>"$t/err"
check "showUntrackedFiles=no: an untracked file is warned about, here and in the run's file" \
	"$(grep -c "review worktree was dirty; resetting it: $wt" "$t/err" "$t/run/warnings-untracked.txt" 2>&1 | sed 's/.*://' | paste -sd, -)" 1,1
check "showUntrackedFiles=no: then removed" "$([[ -e "$wt/untracked-only" ]] && echo there || echo gone)" gone
# A status git can't give (a setting it rejects): no reset and no clean, an error.
git -C "$clone" config status.showUntrackedFiles bogus
echo x >"$wt/untracked-only"
review_worktree "$clone" h/o/r/7 feat/renamed "$head2" 2>"$t/err" && rc=0 || rc=$?
check "an unreadable status: refused, nothing removed" \
	"$rc $(cat "$wt/untracked-only" 2>&1) $(grep -c "could not read the status of the review worktree" "$t/err")" "1 x 1"
git -C "$clone" config --unset status.showUntrackedFiles
rm "$wt/untracked-only"

# ── a repo and its fork in one clone: two PRs #7, both from a branch feat/x ──
# Both match the clone (its origin and its fork remote). They hold different locks (their state folders), so their
# refs, worktrees and pins must be apart too.
git -C "$seed" checkout -q -b fork-x main
echo fork >"$seed/g"
git -C "$seed" add g
git -C "$seed" commit -q -m fork
git -C "$seed" checkout -q main
git init -q --bare -b main "$t/fork.git"
git -C "$seed" push -q "$t/fork.git" main fork-x:feat/x fork-x:refs/pull/7/head
headf=$(git -C "$seed" rev-parse fork-x)
git -C "$clone" remote add fork https://h/me/r.git
PR_STATE_DIR="$t/state/h/me/r/7"
fetch_pr "$clone" https://h/me/r.git h/me/r/7 main
review_worktree "$clone" h/me/r/7 feat/x "$headf" 2>"$t/err"
wtf=$WORKTREE_DIR
check "fork #7: its own refs, upstream #7's unchanged" \
	"$(git -C "$clone" rev-parse refs/pr-review/h/me/r/7/head refs/pr-review/h/o/r/7/head | paste -sd, -)" "$headf,$head2"
check "fork #7: its own worktree" "$wtf" "$t/repos/r.reviews/h/me/r/feat-x/7"
check "fork #7: at its head; upstream #7's worktree unchanged" "$(git -C "$wtf" rev-parse HEAD) $(git -C "$wt" rev-parse HEAD)" "$headf $head2"
check "fork #7: the fork's file only in its worktree" "$(cat "$wtf/g") $([[ -e "$wt/g" ]] && echo there || echo none)" "fork none"
mark_round "$clone" h/me/r/7 1 "$headf"
check "fork #7: its pin; upstream #7's round-1 pins unchanged" \
	"$(git -C "$clone" rev-parse refs/pr-review/h/me/r/7/round-1 refs/pr-review/h/o/r/7/round-1 refs/pr-review/h/o/r/7/round-1-base | paste -sd, -)" \
	"$headf,$head1,$base1"
check "fork #7: round_shas of each" "$(round_shas "$wt" h/me/r/7 1 "" "") $(round_shas "$wt" h/o/r/7 1 "" "")" \
	"$headf"$'\n'"$base2 $head1"$'\n'"$base1"
PR_STATE_DIR="$t/state/h/o/r/7"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err"
check "upstream #7 again: its worktree, the fork's untouched" "$WORKTREE_DIR $(git -C "$wtf" rev-parse HEAD)" "$wt $headf"

# ── my own PR: its branch is checked out in my clone ──
git -C "$clone" -c core.hooksPath=/dev/null checkout -q -b feat/x origin/feat/x
before=$(snapshot)
PR_STATE_DIR="$t/state/h/o/r/8"
fetch_pr "$clone" "$url" h/o/r/8 main
review_worktree "$clone" h/o/r/8 feat/x "$(git -C "$clone" rev-parse refs/pr-review/h/o/r/8/head)" 2>"$t/err"
check "own PR: worktree made" "$WORKTREE_DIR" "$t/repos/r.reviews/h/o/r/feat-x/8"
check "own PR: detached at the branch head" "$(git -C "$WORKTREE_DIR" rev-parse HEAD)" "$head1"
check "own PR: my clone is unchanged" "$(snapshot)" "$before"

# ── head branch main on a fork ──
PR_STATE_DIR="$t/state/h/o/r/10"
review_worktree "$clone" h/o/r/10 main "$head1" 2>"$t/err"
check "fork main: path" "$WORKTREE_DIR" "$t/repos/r.reviews/h/o/r/main/10"

# ── a 200-character head branch with spaces and unicode ──
PR_STATE_DIR="$t/state/h/o/r/11"
review_worktree "$clone" h/o/r/11 "$long/ünï cödé" "$head1" 2>"$t/err"
check "long unicode branch: path" "$WORKTREE_DIR" "$t/repos/r.reviews/h/o/r/${long:0:60}/11"
check "long unicode branch: pr.json keeps the name" "$(pr_json_get head_branch)" "$long/ünï cödé"
check "a name is not a commit ID" "$(review_worktree "$clone" h/o/r/11 x HEAD 2>&1 | grep -c 'not a commit ID')" 1

# ── a folder in the way ──
PR_STATE_DIR="$t/state/h/o/r/9"
mkdir -p "$t/repos/r.reviews/h/o/r/stray/9"
echo keep >"$t/repos/r.reviews/h/o/r/stray/9/mine.txt"
review_worktree "$clone" h/o/r/9 stray "$head1" 2>"$t/err" && rc=0 || rc=$?
check "in the way: fails" "$rc" 1
check "in the way: names the path" "$(grep -c "$t/repos/r.reviews/h/o/r/stray/9 is in the way" "$t/err")" 1
check "in the way: left in place" "$(cat "$t/repos/r.reviews/h/o/r/stray/9/mine.txt")" keep

# ── a folder in my clone, or a linked worktree, is not a clone: no .reviews folder inside a working tree ──
mkdir -p "$clone/src"
check "a subfolder of the clone: refused" "$(review_worktree "$clone/src" h/o/r/9 x "$head1" 2>&1 | grep -c "is not the top folder of a clone")" 1
check "a subfolder of the clone: no .reviews in it" "$(ls -a "$clone/src")" $'.\n..'
check "a review worktree as the clone: refused" "$(review_worktree "$t/repos/r.reviews/h/o/r/main/10" h/o/r/9 x "$head1" 2>&1 | grep -c "is not the top folder of a clone")" 1
check "a review worktree as the clone: no .reviews next to it" "$(ls "$t/repos/r.reviews/h/o/r/main")" 10
rmdir "$clone/src"

# ── a clone reached through a symlink: the .reviews folder goes next to the real clone ──
git init -q "$t/outer"
ln -s "$clone" "$t/outer/dep"
outer_status=$(git -C "$t/outer" status --porcelain --untracked-files=all)
PR_STATE_DIR="$t/state/h/o/r/14"
review_worktree "$t/outer/dep" h/o/r/14 sym "$head1" 2>"$t/err"
check "a symlink in another checkout: the worktree is next to the real clone" "$WORKTREE_DIR" "$t/repos/r.reviews/h/o/r/sym/14"
check "a symlink in another checkout: nothing new in that checkout" \
	"$(git -C "$t/outer" status --porcelain --untracked-files=all) $(find "$t/outer" -mindepth 1 -maxdepth 1 ! -name .git)" "$outer_status $t/outer/dep"
ln -s "$clone" "$t/link-r"
PR_STATE_DIR="$t/state/h/o/r/15"
review_worktree "$t/link-r" h/o/r/15 sym "$head1" 2>"$t/err"
check "a symlink outside any checkout: the worktree is next to the real clone" \
	"$WORKTREE_DIR $(git -C "$WORKTREE_DIR" rev-parse HEAD) $([[ -e "$t/link-r.reviews" ]] && echo there || echo none)" \
	"$t/repos/r.reviews/h/o/r/sym/15 $head1 none"
# A folder of the .reviews tree that leads into another checkout: the worktree would land in that working tree.
ln -s "$t/outer" "$t/repos/r.reviews/h/o/r/into"
PR_STATE_DIR="$t/state/h/o/r/16"
review_worktree "$clone" h/o/r/16 into "$head1" 2>"$t/err" && rc=0 || rc=$?
check "a .reviews folder that leads into another checkout: refused" \
	"$rc $(grep -c "would be inside the working tree of $t/outer" "$t/err")" "1 1"
check "a .reviews folder that leads into another checkout: nothing made there" \
	"$(git -C "$t/outer" status --porcelain --untracked-files=all) $(find "$t/outer" -mindepth 1 -maxdepth 1 ! -name .git)" "$outer_status $t/outer/dep"
rm "$t/repos/r.reviews/h/o/r/into" "$t/outer/dep" "$t/link-r"

# ── a review folder deleted outside git, and another clone of the repo put at its path ──
# The clone still lists the path as its worktree; the folder there is not one. It is never reset or cleaned.
PR_STATE_DIR="$t/state/h/o/r/12"
review_worktree "$clone" h/o/r/12 swap "$head2" 2>"$t/err"
swap="$WORKTREE_DIR"
rm -rf "$swap"
git clone -q "$url" "$swap"
git -C "$swap" checkout -q -b work
echo edit >>"$swap/f"
echo new >"$swap/untracked"
other() { # the independent clone's state
	git -C "$swap" symbolic-ref HEAD
	git -C "$swap" rev-parse HEAD
	git -C "$swap" status --porcelain
	cat "$swap/f" "$swap/untracked"
}
other_before=$(other)
# head1 is in that clone too (its feat/x), so a checkout there would succeed.
review_worktree "$clone" h/o/r/12 swap "$head1" 2>"$t/err" && rc=0 || rc=$?
check "another clone at the path: refused" "$rc:$(grep -c "$swap is in the way" "$t/err")" 1:1
check "another clone at the path: untouched" "$(other)" "$other_before"
# Its branch renamed, the PR's default path is elsewhere: a new worktree there; the clone at the saved path is untouched.
review_worktree "$clone" h/o/r/12 swap2 "$head2" 2>"$t/err"
check "another clone at the saved path: a new worktree at the default path" "$WORKTREE_DIR" "$t/repos/r.reviews/h/o/r/swap2/12"
check "another clone at the saved path: a note" "$(grep -c "$swap is no longer this PR's review worktree" "$t/err")" 1
check "another clone at the saved path: untouched" "$(other)" "$other_before"
# A plain folder of mine at the path.
rm -rf "$t/repos/r.reviews/h/o/r/swap2/12"
mkdir -p "$t/repos/r.reviews/h/o/r/swap2/12/sub"
echo mine >"$t/repos/r.reviews/h/o/r/swap2/12/sub/x"
review_worktree "$clone" h/o/r/12 swap2 "$head2" 2>"$t/err" && rc=0 || rc=$?
check "a plain folder at the path: refused, untouched" "$rc:$(cat "$t/repos/r.reviews/h/o/r/swap2/12/sub/x")" 1:mine
rm -rf "$swap" "$t/repos/r.reviews/h/o/r/swap2/12"

# ── a deleted worktree folder is made again; another missing worktree of the clone keeps its registration ──
# $t/usb: a worktree of mine on a volume that is not mounted now. Only explicit maintenance may prune it.
git -C "$clone" -c core.hooksPath=/dev/null worktree add -q --detach "$t/usb" HEAD
mv "$t/usb" "$t/usb-away"
usb_admin=$(git -C "$t/usb-away" rev-parse --git-dir)
PR_STATE_DIR="$t/state/h/o/r/10"
rm -rf "$t/repos/r.reviews/h/o/r/main/10"
review_worktree "$clone" h/o/r/10 main "$head2" 2>"$t/err"
check "deleted worktree: made again" "$(git -C "$WORKTREE_DIR" rev-parse HEAD)" "$head2"
check "deleted worktree: a single registration of its path" "$(git -C "$clone" worktree list --porcelain | grep -c "^worktree $WORKTREE_DIR$")" 1
check "another missing worktree: still registered" "$(git -C "$clone" worktree list --porcelain | grep -c "^worktree $t/usb$") $([[ -d "$usb_admin" ]] && echo kept)" "1 kept"
mv "$t/usb-away" "$t/usb"
check "another missing worktree: works again once back" "$(git -C "$t/usb" rev-parse HEAD)" "$(git -C "$clone" rev-parse HEAD)"
# A deleted review folder whose registration I locked: left alone, an error.
git -C "$clone" worktree lock "$WORKTREE_DIR"
rm -rf "$WORKTREE_DIR"
review_worktree "$clone" h/o/r/10 main "$head2" 2>"$t/err" && rc=0 || rc=$?
check "deleted and locked: refused, still registered" "$rc $(git -C "$clone" worktree list --porcelain | grep -c "^worktree $t/repos/r.reviews/h/o/r/main/10$")" "1 1"
git -C "$clone" worktree unlock "$t/repos/r.reviews/h/o/r/main/10"
review_worktree "$clone" h/o/r/10 main "$head2" 2>"$t/err"
check "deleted, then unlocked: made again" "$(git -C "$WORKTREE_DIR" rev-parse HEAD)" "$head2"

check "hooks never ran" "$([[ -e "$t/hook-ran" ]] && echo ran || echo no)" no
git -C "$clone" worktree add -q --detach "$t/control" HEAD
check "control: plain git runs the hook" "$([[ -e "$t/hook-ran" ]] && echo ran || echo no)" ran

# ── the review copy is private: owner-only, whatever the umask ──
# A clone kept in a 0700 folder must not get a readable copy next to it. A new .reviews folder, the folders the tool
# makes in it and the checked-out files are the owner's only; an existing .reviews folder is made 0700.
# shellcheck disable=SC2012 # the mode column only
mode() { ls -ld "$1" | cut -c1-10; }
git clone -q "$url" "$t/private/r"
PR_STATE_DIR="$t/state/private/7"
fetch_pr "$t/private/r" "$url" h/o/r/7 main
(umask 022 && review_worktree "$t/private/r" h/o/r/7 feat/x "$head1" 2>"$t/err")
wtp="$t/private/r.reviews/h/o/r/feat-x/7"
check "private: a new .reviews folder is 0700 under umask 022" "$(mode "$t/private/r.reviews")" drwx------
check "private: the folders made in it are 0700" "$(mode "$t/private/r.reviews/h/o/r/feat-x")" drwx------
check "private: the review worktree's folder is 0700" "$(mode "$wtp")" drwx------
check "private: a checked-out file is not group or other readable" "$(mode "$wtp/f")" -rw-------
chmod 755 "$t/repos/r.reviews"
PR_STATE_DIR="$t/state/h/o/r/7"
(umask 022 && review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err")
check "private: an existing .reviews folder at 0755 is made 0700" "$(mode "$t/repos/r.reviews")" drwx------

# ── the clone's lock for a PR ──
# Keyed by the clone's physical path, in its .reviews folder: a symlink to the clone names the same lock.
ln -s "$clone" "$t/clone-link"
got=$(
	bash -c 'for lib in clones state worktree; do source "$1/lib/$lib.sh"; done
	clone_lock "$2" h/o/r/7 && echo "$CLONE_LOCK" && cat "$CLONE_LOCK/pid" && echo "$$" && sleep 1' _ "$root" "$t/clone-link" 2>&1 &
	sleep 0.5
	bash -c 'for lib in clones state worktree; do source "$1/lib/$lib.sh"; done
		clone_lock "$2" h/o/r/7 || echo "refused $CLONE_LOCK."' _ "$root" "$clone" 2>&1
	wait
)
check "clone lock: in <clone>.reviews/.locks/<pr-key>, through a symlink too" "$(sed -n 1p <<<"$got")" "$t/repos/r.reviews/.locks/h/o/r/7"
check "clone lock: with the run's PID" "$(sed -n 2p <<<"$got")" "$(sed -n 3p <<<"$got")"
check "clone lock: another run on the same clone and PR is refused" "$(sed -n 4,5p <<<"$got")" \
	"Error: another review of this PR is running (pid $(sed -n 3p <<<"$got")). Lock: $t/repos/r.reviews/.locks/h/o/r/7
refused ."
check "clone lock: another PR of the clone is not" "$(bash -c 'for lib in clones state worktree; do source "$1/lib/$lib.sh"; done
	clone_lock "$2" h/o/r/8 && lock_release "$CLONE_LOCK" && [[ ! -e "$CLONE_LOCK" ]] && echo ok' _ "$root" "$clone" 2>&1)" ok
check "clone lock: nothing in the clone or its .git" "$(find "$clone" -name '.locks' | wc -l | tr -d ' ')" 0
# A repo named .locks: its lock is <clone>.reviews/.locks/h/o/.locks/1, and the folder made 0700 is <clone>.reviews,
# whose /.locks/<pr-key> is stripped as the known suffix it is, not as the shortest one that matches /.locks/*.
chmod 755 "$t/repos/r.reviews"
check "clone lock: a repo named .locks: its lock" "$(bash -c 'for lib in clones state worktree; do source "$1/lib/$lib.sh"; done
	clone_lock "$2" h/o/.locks/1 && echo "$CLONE_LOCK" && lock_release "$CLONE_LOCK"' _ "$root" "$clone" 2>&1)" \
	"$t/repos/r.reviews/.locks/h/o/.locks/1"
check "clone lock: a repo named .locks: <clone>.reviews is made 0700" "$(mode "$t/repos/r.reviews")" drwx------
rm "$t/clone-link"

# ── a .reviews folder that is not the tool's: the clone lock refuses it before it makes or changes anything ──
# <clone>.reviews another checkout, or a symlink to one: the lock would make .locks/ in that checkout and make its top
# folder 0700. Refused, naming it; the checkout's files, mode and status stay as they were.
git clone -q "$url" "$t/f4/r"
other_checkout() { # <dir>: a checkout of mine, 0755, with a committed file
	git init -q -b main "$1"
	echo mine >"$1/file"
	git -C "$1" add file
	git -C "$1" commit -q -m mine
	chmod 755 "$1"
}
checkout_state() { # <dir>: a checkout's mode, files and status
	mode "$1"
	(cd "$1" && find . -path ./.git -prune -o -print | LC_ALL=C sort)
	git -C "$1" status --porcelain --untracked-files=all
	cat "$1/file"
}
take_f4() { # the clone lock of $t/f4/r for h/o/r/7, released at once: "taken <lock>", or its error and "refused"
	(clone_lock "$t/f4/r" h/o/r/7 && echo "taken $CLONE_LOCK" && lock_release "$CLONE_LOCK") 2>&1 || echo refused
}
other_checkout "$t/f4/r.reviews"
other_before=$(checkout_state "$t/f4/r.reviews")
got=$(take_f4)
check "clone lock: a .reviews folder that is another checkout: refused, naming it" \
	"$(grep -c "^Error: $t/f4/r.reviews is not this tool's folder" <<<"$got") $(tail -1 <<<"$got")" "1 refused"
check "clone lock: a .reviews folder that is another checkout: its mode, files and status unchanged, no .locks" \
	"$(checkout_state "$t/f4/r.reviews")" "$other_before"
rm -rf "$t/f4/r.reviews"
other_checkout "$t/f4/other"
ln -s "$t/f4/other" "$t/f4/r.reviews"
other_before=$(checkout_state "$t/f4/other")
got=$(take_f4)
check "clone lock: a .reviews symlink to another checkout: refused, naming it" \
	"$(grep -c "^Error: $t/f4/r.reviews is not this tool's folder" <<<"$got") $(tail -1 <<<"$got")" "1 refused"
check "clone lock: a .reviews symlink to another checkout: its mode, files and status unchanged, no .locks" \
	"$(checkout_state "$t/f4/other")" "$other_before"
# A .locks folder in .reviews that leads elsewhere: nothing made there.
rm "$t/f4/r.reviews"
mkdir -p "$t/f4/r.reviews" "$t/f4/away"
ln -s "$t/f4/away" "$t/f4/r.reviews/.locks"
got=$(take_f4)
check "clone lock: a .locks symlink out of .reviews: refused, nothing made where it leads" \
	"$(grep -c "leads out of $t/f4/r.reviews" <<<"$got") $(tail -1 <<<"$got") $(ls -A "$t/f4/away")" "1 refused "
# A plain .reviews folder made before the folders were private: used, and made 0700.
rm -rf "$t/f4/r.reviews"
mkdir "$t/f4/r.reviews"
chmod 755 "$t/f4/r.reviews"
check "clone lock: a plain .reviews folder at 0755: taken, and the folder made 0700" \
	"$(take_f4) $(mode "$t/f4/r.reviews")" "taken $t/f4/r.reviews/.locks/h/o/r/7 drwx------"
# review_worktree, reusing a saved worktree, checks the folder too before it makes it 0700: here a symlink to a folder
# elsewhere, holding a worktree of the clone.
rm -rf "$t/f4/r.reviews"
mkdir "$t/f4/away/reviews"
chmod 755 "$t/f4/away/reviews"
ln -s "$t/f4/away/reviews" "$t/f4/r.reviews"
git -C "$t/f4/r" worktree add -q --detach "$t/f4/r.reviews/h/o/r/x/7" "$head1"
PR_STATE_DIR="$t/state/f4/7"
pr_json_set worktree "$t/f4/r.reviews/h/o/r/x/7"
review_worktree "$t/f4/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
check "review_worktree: a .reviews symlink: refused, naming it; the folder it leads to keeps its mode" \
	"$rc $(grep -c "^Error: $t/f4/r.reviews is not this tool's folder" "$t/err") $(mode "$t/f4/away/reviews")" \
	"1 1 drwxr-xr-x"
git -C "$t/f4/r" worktree remove --force "$t/f4/r.reviews/h/o/r/x/7"
rm "$t/f4/r.reviews"
# A .reviews folder with a .git that git cannot read: a linked worktree's .git file whose admin folder is gone (its
# clone deleted, or on a volume that is not mounted), an empty or broken .git folder, a broken .git symlink. Git sees no
# repository there, yet it is (or was) a checkout. Refused, naming it, by the clone lock and by review_worktree; the
# folder keeps its mode and files, and no .locks is made.
dotgit() { # <dir> <kind>: a .git of that kind in <dir>
	case "$2" in
	file) echo "gitdir: $t/f4/gone/.git/worktrees/x" >"$1/.git" ;;
	empty) mkdir "$1/.git" ;;
	broken) mkdir "$1/.git" && echo junk >"$1/.git/HEAD" ;;
	symlink) ln -s "$t/f4/gone/.git" "$1/.git" ;;
	esac
}
folder_state() { # <dir>: its mode, its files and a note's contents
	mode "$1"
	(cd "$1" && find . | LC_ALL=C sort)
	cat "$1/notes"
}
PR_STATE_DIR="$t/state/f4git/7"
for kind in file empty broken symlink; do
	mkdir "$t/f4/r.reviews"
	echo mine >"$t/f4/r.reviews/notes"
	dotgit "$t/f4/r.reviews" "$kind"
	chmod 755 "$t/f4/r.reviews"
	dotgit_before=$(folder_state "$t/f4/r.reviews")
	got=$(take_f4)
	check "clone lock: a .reviews with a .git git cannot read ($kind): refused, naming it" \
		"$(grep -c "^Error: $t/f4/r.reviews is not this tool's folder" <<<"$got") $(tail -1 <<<"$got")" "1 refused"
	check "clone lock: a .reviews with a .git git cannot read ($kind): its mode and files unchanged, no .locks" \
		"$(folder_state "$t/f4/r.reviews")" "$dotgit_before"
	review_worktree "$t/f4/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
	check "review_worktree: a .reviews with a .git git cannot read ($kind): refused, naming it, unchanged" \
		"$rc $(grep -c "^Error: $t/f4/r.reviews is not this tool's folder" "$t/err") $(folder_state "$t/f4/r.reviews")" \
		"1 1 $dotgit_before"
	rm -rf "$t/f4/r.reviews"
done
# A .git that git cannot read in a folder on the way from .reviews to the lock or the worktree: nothing made below it.
mkdir -p "$t/f4/r.reviews/.locks" "$t/f4/r.reviews/h/o"
dotgit "$t/f4/r.reviews/.locks" file
dotgit "$t/f4/r.reviews/h/o" symlink
got=$(take_f4)
check "clone lock: a .git git cannot read in .reviews/.locks: refused, naming it, nothing made in it" \
	"$(grep -c "^Error: $t/f4/r.reviews/.locks/h/o/r/7 is inside $t/f4/r.reviews/.locks, which has a .git" <<<"$got") $(tail -1 <<<"$got") $(ls -A "$t/f4/r.reviews/.locks")" \
	"1 refused .git"
review_worktree "$t/f4/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
check "review_worktree: a .git git cannot read on the way to a new worktree: refused, naming it, nothing made" \
	"$rc $(grep -c "is inside $t/f4/r.reviews/h/o, which has a .git" "$t/err") $(ls -A "$t/f4/r.reviews/h/o")" \
	"1 1 .git"
# On the way to a saved worktree that review_worktree would reset: no reset, its untracked file kept.
rm -rf "$t/f4/r.reviews"
review_worktree "$t/f4/r" h/o/r/7 x "$head1" 2>"$t/err"
echo mine >"$WORKTREE_DIR/untracked"
dotgit "$t/f4/r.reviews/h/o" file
review_worktree "$t/f4/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
check "review_worktree: a .git git cannot read on the way to the saved worktree: refused, not reset" \
	"$rc $(grep -c "is inside $t/f4/r.reviews/h/o, which has a .git" "$t/err") $(cat "$t/f4/r.reviews/h/o/r/x/7/untracked")" \
	"1 1 mine"
git -C "$t/f4/r" worktree remove --force "$t/f4/r.reviews/h/o/r/x/7"
rm -rf "$t/f4/r.reviews"
# The folder the clone and .reviews are in has a .git that git cannot read: .reviews would be in that checkout.
git clone -q "$url" "$t/f4p/r"
dotgit "$t/f4p" file
got=$( (clone_lock "$t/f4p/r" h/o/r/7 && echo "taken $CLONE_LOCK" && lock_release "$CLONE_LOCK") 2>&1 || echo refused)
check "clone lock: the clone's folder has a .git git cannot read: refused, naming it, no .reviews made" \
	"$(grep -c "^Error: $t/f4p/r.reviews is not this tool's folder: a folder it is in, $t/f4p, has a .git" <<<"$got") $(tail -1 <<<"$got") $([[ -e "$t/f4p/r.reviews" ]] && echo made || echo none)" \
	"1 refused none"
# Higher up: the clone at <outer>/vendor/r (or <outer>/x/vendor/r), <outer>/.git a file that points at a missing admin
# folder (or a broken symlink). Git, run below <outer>, finds no checkout there (clone_problem accepts the clone), yet
# .reviews would be in <outer>'s. Refused by the clone lock and by review_worktree, naming <outer>; no .reviews is made,
# and <outer> keeps its files and modes.
outer_state() { # <dir>: its folders and files, with their modes, the clone left out
	local f
	(cd "$1" && find . -path ./vendor/r -prune -o -path ./x/vendor/r -prune -o -print | LC_ALL=C sort) |
		while IFS= read -r f; do printf '%s %s\n' "$(mode "$1/$f")" "$f"; done
}
for case in "file vendor" "symlink x/vendor"; do
	kind=${case% *} o="$t/f4o-${case% *}" sub=${case#* }
	git clone -q "$url" "$o/$sub/r"
	echo mine >"$o/notes"
	dotgit "$o" "$kind"
	chmod 755 "$o"
	outer_before=$(outer_state "$o")
	# Git sees no checkout there: only the .git says it, which clone_problem (lib/clones.sh) also asks.
	check "control: git sees no checkout above $sub/r (.git $kind in its outer folder)" \
		"$(toplevel_of "$o/$sub" || echo none)" none
	check "a .git git cannot read ($kind) above $sub/r: clone_problem names it" \
		"$(clone_problem "$o/$sub/r")" "below $o, which has a .git (a checkout's, even when git cannot read it), where its .reviews folder would go"
	got=$( (clone_lock "$o/$sub/r" h/o/r/7 && echo "taken $CLONE_LOCK" && lock_release "$CLONE_LOCK") 2>&1 || echo refused)
	check "clone lock: a .git git cannot read ($kind) above $sub/r: refused, naming it, no .reviews made" \
		"$(grep -c "^Error: $o/$sub/r.reviews is not this tool's folder: a folder it is in, $o, has a .git" <<<"$got") $(tail -1 <<<"$got") $([[ -e "$o/$sub/r.reviews" ]] && echo made || echo none)" \
		"1 refused none"
	PR_STATE_DIR="$t/state/f4o-$kind/7"
	review_worktree "$o/$sub/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
	check "review_worktree: a .git git cannot read ($kind) above $sub/r: refused, naming it, no .reviews made" \
		"$rc $(grep -c "^Error: $o/$sub/r.reviews is not this tool's folder: a folder it is in, $o, has a .git" "$t/err") $([[ -e "$o/$sub/r.reviews" ]] && echo made || echo none)" \
		"1 1 none"
	check "a .git git cannot read ($kind) above $sub/r: the outer folder keeps its files and modes" \
		"$(outer_state "$o")" "$outer_before"
done
# Control: a deep layout with no .git above the clone: the lock is taken and the worktree made.
git clone -q "$url" "$t/f4deep/a/b/vendor/r"
got=$( (clone_lock "$t/f4deep/a/b/vendor/r" h/o/r/7 && echo "taken $CLONE_LOCK" && lock_release "$CLONE_LOCK") 2>&1 ||
	echo refused)
PR_STATE_DIR="$t/state/f4deep/7"
review_worktree "$t/f4deep/a/b/vendor/r" h/o/r/7 x "$head1" 2>"$t/err" && rc=0 || rc=$?
check "control: a deep clone with no .git above it: lock taken, worktree made" \
	"$got $rc $(git -C "$t/f4deep/a/b/vendor/r.reviews/h/o/r/x/7" rev-parse HEAD 2>&1)" \
	"taken $t/f4deep/a/b/vendor/r.reviews/.locks/h/o/r/7 0 $head1"
# Control: names close to .git (.github, .gitignore) in a plain .reviews folder are not a .git.
mkdir -p "$t/f4/r.reviews/.github"
touch "$t/f4/r.reviews/.gitignore"
check "clone lock: control: a .reviews with .github and .gitignore in it is taken" "$(take_f4)" \
	"taken $t/f4/r.reviews/.locks/h/o/r/7"
rm -rf "$t/f4/r.reviews"

# ── the PR's state folder and the clone's lock or review worktree in one place ──
# GH_PR_REVIEW_STATE=<clone>.reviews/.locks makes the PR's state folder the clone's lock folder for the PR: taking the
# lock would claim the state folder, and releasing it would delete the PR's history. A state folder inside the lock is
# deleted with it too. Refused, naming both; the state folder keeps its runs, pr.json and lock.
locks="$t/repos/r.reviews/.locks"
state_folder() { # <dir>: a PR's state folder, with a round, pr.json and its held lock
	mkdir -p "$1/round-1" "$1/lock"
	echo '{"worktree":"x"}' >"$1/pr.json"
	echo 1 >"$1/lock/pid"
	echo round >"$1/round-1/review.md"
}
state_files() { # <dir>
	(cd "$1" && find . | LC_ALL=C sort && cat pr.json lock/pid round-1/review.md)
}
clone_lock_with_state() { # <state> <pr-key>: the clone lock of my clone, then released, with <state> the PR's folder
	(PR_STATE_DIR=$1 && clone_lock "$clone" "$2" && echo taken && lock_release "$CLONE_LOCK") 2>&1 || echo refused
}
state_folder "$locks/h/o/r/7"
state_before=$(state_files "$locks/h/o/r/7")
got=$(clone_lock_with_state "$locks/h/o/r/7" h/o/r/7)
check "state folder = the clone lock: refused, naming both" \
	"$(grep -c "^Error: the clone's lock for the PR, $locks/h/o/r/7, and the PR's state folder, $locks/h/o/r/7, overlap" <<<"$got") $(tail -1 <<<"$got")" \
	"1 refused"
check "state folder = the clone lock: its runs, pr.json and lock kept" "$(state_files "$locks/h/o/r/7" 2>&1)" "$state_before"
state_folder "$locks/h/o/r/8/state"
state_before=$(state_files "$locks/h/o/r/8/state")
got=$(clone_lock_with_state "$locks/h/o/r/8/state" h/o/r/8)
check "state folder inside the clone lock: refused, its runs, pr.json and lock kept" \
	"$(tail -1 <<<"$got") $(state_files "$locks/h/o/r/8/state" 2>&1)" "refused $state_before"
got=$(clone_lock_with_state "$locks/h/o" h/o/r/9)
check "clone lock inside the state folder: refused, nothing made" \
	"$(tail -1 <<<"$got") $([[ -e "$locks/h/o/r/9" ]] && echo made || echo none)" "refused none"
rm -rf "${locks:?}/h"
# The review worktree: reset and cleaned, it would delete a state folder inside it; one inside the state folder would be
# in the PR's history. Refused, naming both.
PR_STATE_DIR="$wt/.state/h/o/r/7"
state_folder "$PR_STATE_DIR"
pr_json_set worktree "$wt"
state_before=$(state_files "$PR_STATE_DIR")
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err" && rc=0 || rc=$?
check "state folder inside the review worktree: refused, naming both" \
	"$rc $(grep -c "^Error: the review worktree, $wt, and the PR's state folder, $PR_STATE_DIR, overlap" "$t/err")" "1 1"
check "state folder inside the review worktree: its runs, pr.json and lock kept" \
	"$(state_files "$PR_STATE_DIR" 2>&1)" "$state_before"
rm -rf "$wt/.state"
PR_STATE_DIR="$t/repos/r.reviews/h/o/r/st"
review_worktree "$clone" h/o/r/7 st "$head2" 2>"$t/err" && rc=0 || rc=$?
check "review worktree inside the state folder: refused, nothing made" \
	"$rc $(grep -c "^Error: the review worktree, $PR_STATE_DIR/7, and the PR's state folder" "$t/err") $([[ -e "$PR_STATE_DIR/7" ]] && echo made || echo none)" \
	"1 1 none"
rm -rf "$PR_STATE_DIR"
# The same through another spelling of a path: on a case-insensitive file system (macOS's default), …/FEAT-X/7 is the
# folder …/feat-x/7, though the strings differ. The state folder is in the worktree, the lock, or holds the worktree:
# refused, and the saved round is still there, at the path it was saved at. On a case-sensitive one the two spellings
# are two folders: nothing overlaps (a control).
touch "$t/CaseProbe"
if [[ -e "$t/caseprobe" ]]; then caseless=true; else caseless=false; fi
rm "$t/CaseProbe"
alias_state="$t/repos/r.reviews/h/o/r/FEAT-X/7/.state/h/o/r/7"
PR_STATE_DIR=$alias_state
state_folder "$alias_state"
pr_json_set worktree "$wt"
state_before=$(state_files "$alias_state")
echo junk >"$wt/untracked"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err" && rc=0 || rc=$?
alias_lock="$t/repos/r.reviews/.LOCKS/h/o/r/7"
state_folder "$alias_lock"
lock_before=$(state_files "$alias_lock")
got=$(clone_lock_with_state "$alias_lock" h/o/r/7)
alias_st="$t/repos/r.reviews/h/o/r/ST"
mkdir -p "$alias_st"
echo round >"$alias_st/review.md"
PR_STATE_DIR=$alias_st
review_worktree "$clone" h/o/r/7 st "$head2" 2>"$t/err-st" && rc_st=0 || rc_st=$?
if [[ "$caseless" == true ]]; then
	check "state folder inside the review worktree through another spelling: refused, naming both, no reset" \
		"$rc $(grep -c "^Error: the review worktree, $wt, and the PR's state folder, $alias_state, overlap" "$t/err") $(cat "$wt/untracked")" \
		"1 1 junk"
	check "state folder inside the review worktree through another spelling: the saved round still at its path" \
		"$(state_files "$alias_state" 2>&1)" "$state_before"
	check "state folder = the clone lock through another spelling: refused, naming both, the saved round still at its path" \
		"$(grep -c "^Error: the clone's lock for the PR, $locks/h/o/r/7, and the PR's state folder, $alias_lock, overlap" <<<"$got") $(tail -1 <<<"$got") $(state_files "$alias_lock" 2>&1)" \
		"1 refused $lock_before"
	check "review worktree inside the state folder through another spelling: refused, nothing made" \
		"$rc_st $(grep -c "^Error: the review worktree, $t/repos/r.reviews/h/o/r/st/7, and the PR's state folder" "$t/err-st") $(ls "$alias_st")" \
		"1 1 review.md"
	echo "skip state folder in a folder whose name differs in case only, apart: a case-sensitive file system's"
	rm -rf "$wt/.state" "$alias_lock" "$alias_st"
else
	echo "skip state folder in the review worktree, the lock or holding the worktree through another spelling: a" \
		"case-insensitive file system's"
	check "control: case-sensitive: a state folder in a folder whose name differs in case only: no overlap, kept" \
		"$rc $(cat "$alias_state/round-1/review.md") $([[ -e "$wt/untracked" ]] && echo there || echo cleaned)" \
		"0 round cleaned"
	check "control: case-sensitive: a lock folder whose name differs in case only: taken, the other kept" \
		"$(tail -1 <<<"$got") $(state_files "$alias_lock" 2>&1)" "taken $lock_before"
	check "control: case-sensitive: a worktree in a folder whose name differs in case only: made, the other kept" \
		"$rc_st $(cat "$alias_st/review.md") $([[ -e "$alias_st/7" ]] && echo made || echo none)" "0 round none"
	git -C "$clone" worktree remove --force "$t/repos/r.reviews/h/o/r/st/7"
	rm -rf "$t/repos/r.reviews/h/o/r/FEAT-X" "$t/repos/r.reviews/.LOCKS" "$alias_st" "$t/repos/r.reviews/h/o/r/st"
fi
rm -f "$wt/untracked"
# The same through a symlink followed by "..": current/../state is the state folder in the folder current leads to,
# not the one beside current. With both there, a logical cd (which takes ".." by name) finds the wrong one. Here
# current leads into the worktree (then the lock): refused, the saved round still at its path, and no reset.
mkdir -p "$t/f22/state/h/o/r/7" "$wt/sub"
ln -s "$wt/sub" "$t/f22/current"
dotdot_state="$t/f22/current/../state/h/o/r/7"
state_folder "$wt/state/h/o/r/7"
check "control: current/../state is the state folder in the worktree" \
	"$([[ "$dotdot_state" -ef "$wt/state/h/o/r/7" && ! "$dotdot_state" -ef "$t/f22/state/h/o/r/7" ]] && echo inner)" inner
check "paths_overlap: a symlink then ..: the worktree and the state folder in it overlap" \
	"$(paths_overlap "$wt" "$dotdot_state" && echo overlap)" overlap
PR_STATE_DIR=$dotdot_state
pr_json_set worktree "$wt"
state_before=$(state_files "$wt/state/h/o/r/7")
echo junk >"$wt/untracked"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err" && rc=0 || rc=$?
check "state folder inside the review worktree through a symlink then ..: refused, naming both, no reset" \
	"$rc $(grep -c "^Error: the review worktree, $wt, and the PR's state folder, $dotdot_state, overlap" "$t/err") $(cat "$wt/untracked" 2>&1)" \
	"1 1 junk"
check "state folder inside the review worktree through a symlink then ..: the saved round still at its path" \
	"$(state_files "$wt/state/h/o/r/7" 2>&1)" "$state_before"
rm -rf "$wt/state" "$wt/untracked"
mkdir -p "$locks/h/o/r/7/sub"
rm "$t/f22/current"
ln -s "$locks/h/o/r/7/sub" "$t/f22/current"
state_folder "$locks/h/o/r/7/state/h/o/r/7"
state_before=$(state_files "$locks/h/o/r/7/state/h/o/r/7")
got=$(clone_lock_with_state "$dotdot_state" h/o/r/7)
check "state folder inside the clone lock through a symlink then ..: refused, naming both, the saved round kept" \
	"$(grep -c "^Error: the clone's lock for the PR, $locks/h/o/r/7, and the PR's state folder, $dotdot_state, overlap" <<<"$got") $(tail -1 <<<"$got") $(state_files "$locks/h/o/r/7/state/h/o/r/7" 2>&1)" \
	"1 refused $state_before"
rm -rf "${locks:?}/h"
# A ".." after a folder that is not there: mkdir -p would make it, then come back; the path is not its name.
mkdir -p "$t/f22/none"
check "paths_overlap: a missing folder then ..: not compared by its name" \
	"$(paths_overlap "$t/f22/none/m/../x" "$t/f22/none/x" && echo overlap)" overlap
# A symlink to a folder that cannot be entered: missing_path cannot say where a path through it leads, and fails.
if [[ $(id -u) == 0 ]]; then
	echo "skip missing_path through a symlink to a folder that cannot be entered: running as root"
else
	mkdir "$t/f22/shut"
	ln -s "$t/f22/shut" "$t/f22/to-shut"
	chmod 000 "$t/f22/shut"
	check "missing_path: through a symlink to a folder that cannot be entered: fails" \
		"$(missing_path "$t/f22/to-shut/x" 2>/dev/null || echo failed)" failed
	check "paths_overlap: through a symlink to a folder that cannot be entered: taken as an overlap" \
		"$(paths_overlap "$t/f22/to-shut/x" "$t/f22/other" 2>/dev/null && echo overlap)" overlap
	chmod 700 "$t/f22/shut"
fi
# Control: a ".." with no symlink before it leads where its name says, out of the worktree: the worktree is reused.
rm "$t/f22/current"
PR_STATE_DIR="$wt/../st-ctl/h/o/r/7"
state_folder "$t/repos/r.reviews/h/o/r/feat-x/st-ctl/h/o/r/7"
pr_json_set worktree "$wt"
review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>"$t/err" && rc=0 || rc=$?
check "control: a .. out of the worktree with no symlink: not an overlap, the worktree reused, the round kept" \
	"$rc $WORKTREE_DIR $(cat "$PR_STATE_DIR/round-1/review.md" 2>&1)" "0 $wt round"
rm -rf "$t/repos/r.reviews/h/o/r/feat-x/st-ctl"
# Controls: paths that are not there yet are compared by their names, below the same folder.
check "paths_overlap: control: two missing paths, one inside the other" "$(paths_overlap "$t/none/a" "$t/none/a/b" && echo overlap)" overlap
check "paths_overlap: control: two missing paths side by side" "$(paths_overlap "$t/none/a" "$t/none/ab" || echo apart)" apart
check "paths_overlap: control: a missing path in an existing one" "$(paths_overlap "$t/repos/none" "$t/repos" && echo overlap)" overlap
check "paths_overlap: control: an existing path beside a missing one" "$(paths_overlap "$t/repos/none" "$t/repos/r" || echo apart)" apart

# ── a saved worktree outside the clone's .reviews folder: left as it is, never reused ──
# An earlier version made the worktree next to a symlink to the clone, under the umask: its folders 0755, its files
# 0644. A checkout does not change the mode of files it leaves as they are, so reusing it would keep the review readable
# by others. It is left as it is, with a warning (in the run's file too), and the review gets a worktree in .reviews.
ln -s "$clone" "$t/link-old"
old_wt="$t/link-old.reviews/h/o/r/old/17"
(umask 022 && mkdir -p "$(dirname "$old_wt")" &&
	git -C "$clone" -c core.hooksPath=/dev/null worktree add -q --detach "$old_wt" "$head1")
echo mine >"$old_wt/untracked"
old_state() { # the old worktree: its HEAD, files, contents and modes
	git -C "$old_wt" rev-parse HEAD
	git -C "$old_wt" status --porcelain --untracked-files=all
	cat "$old_wt/f" "$old_wt/untracked"
	mode "$t/link-old.reviews"
	mode "$old_wt"
	mode "$old_wt/f"
}
old_before=$(old_state)
PR_STATE_DIR="$t/state/h/o/r/17"
pr_json_set worktree "$old_wt"
rm -f "$t/run/warnings-17.txt"
review_worktree "$clone" h/o/r/17 old "$head2" "$t/run/warnings-17.txt" 2>"$t/err" && rc=0 || rc=$?
check "a saved worktree outside .reviews: a new one in .reviews, saved in pr.json" \
	"$rc $WORKTREE_DIR $(pr_json_get worktree) $(git -C "$t/repos/r.reviews/h/o/r/old/17" rev-parse HEAD 2>&1)" \
	"0 $t/repos/r.reviews/h/o/r/old/17 $t/repos/r.reviews/h/o/r/old/17 $head2"
check "a saved worktree outside .reviews: the commit the new one was made at, in pr.json" \
	"$(pr_json_get worktree_sha)" "$head2"
check "a saved worktree outside .reviews: a warning that names it, here and in the run's file" \
	"$(grep -c "^Warning: the saved review worktree $old_wt is outside $t/repos/r.reviews" "$t/err" \
		"$t/run/warnings-17.txt" 2>&1 | sed 's/.*://' | paste -sd, -)" 1,1
check "a saved worktree outside .reviews: left as it is, contents and modes" "$(old_state)" "$old_before"
private_ancestor() { # <dir>: "private" when <dir> or a folder above it, below $t (itself 0700), is 0700
	local d=$1
	while [[ "$d" == "$t/"* ]]; do
		[[ "$(mode "$d")" != drwx------ ]] || {
			echo private
			return
		}
		d=${d%/*}
	done
	echo none
}
check "a saved worktree outside .reviews: the review's folder has a 0700 ancestor" "$(private_ancestor "$WORKTREE_DIR")" \
	private

# ── fetch errors ──
git -C "$clone" update-ref refs/pr-review/h/o/r/7/head "$head1"
mkdir -p "$clone/.git/refs/pr-review/h/o/r/7"
touch "$clone/.git/refs/pr-review/h/o/r/7/head.lock"
fetch_pr "$clone" "$url" h/o/r/7 main 2>"$t/err" && rc=0 || rc=$?
# git names the ref: "cannot lock ref '<ref>'", or from git 2.53 "fetching ref <ref> failed: reference already exists".
check "fetch: a ref lock that stays fails, naming the ref" \
	"$rc:$(grep -q "refs/pr-review/h/o/r/7/head" "$t/err" && echo ref)" 1:ref
(
	sleep 0.3
	rm -f "$clone/.git/refs/pr-review/h/o/r/7/head.lock"
) &
fetch_pr "$clone" "$url" h/o/r/7 main 2>"$t/err" && rc=0 || rc=$?
wait
check "fetch: a ref lock is retried" "$rc:$(git -C "$clone" rev-parse refs/pr-review/h/o/r/7/head)" "0:$head2"
fetch_pr "$clone" "$url" h/o/r/99 main 2>"$t/err" && rc=0 || rc=$?
check "fetch: a missing PR fails" "$rc" 1
check "fetch: the error names the PR" "$(grep -c 'could not fetch PR #99' "$t/err")" 1

# ── a replacement object for the PR head: the review sees the commit it reports ──
# refs/replace/<head2> in my clone swaps in another commit's files (f changed, z added) under the same SHA. The run
# turns replacements off (git_env_clear exports GIT_NO_REPLACE_OBJECTS): checkout and the comparisons see the real one.
blob=$(echo replaced | git -C "$clone" hash-object -w --stdin)
fake=$(printf '100644 blob %s\tf\n100644 blob %s\tz\n' "$blob" "$blob" | git -C "$clone" mktree)
fake=$(git -C "$clone" commit-tree "$fake" -p "$base2" -m fake)
real_f=$(git -C "$clone" show "$head2:f")
git -C "$clone" replace "$head2" "$fake"
replaced() { # <dir>: the files the review sees there, its changes since base2, and the rebased delta's files
	echo "files: $(cat "$1/f") $([[ -e "$1/z" ]] && echo z)"
	echo "names: $(delta_names "$1" "$base2" "$head2" | paste -sd, -)"
	echo "touched: $(changed_files "$1" "$(pick_delta "$1" "$head1" "$base1" "$head2" "$base2")" | paste -sd, -)"
}
want="files: $real_f "$'\n'"names: f"$'\n'"touched: "
check "replace: a new worktree has the real commit's files and changes" "$(
	git_env_clear
	PR_STATE_DIR="$t/state/h/o/r/13"
	review_worktree "$clone" h/o/r/13 repl "$head2" 2>/dev/null && replaced "$WORKTREE_DIR"
)" "$want"
check "replace: a reused worktree is reset to the real commit's files" "$(
	git_env_clear
	PR_STATE_DIR="$t/state/h/o/r/7"
	review_worktree "$clone" h/o/r/7 feat/x "$head2" 2>/dev/null && replaced "$WORKTREE_DIR"
)" "$want"
check "replace: control: plain git sees the replacement" "$(git -C "$clone" show "$head2:f")" replaced
git -C "$clone" replace -d "$head2" >/dev/null
git -C "$clone" worktree remove --force "$t/repos/r.reviews/h/o/r/repl/13"

check "my clone is unchanged after every step" "$(snapshot)" "$before"

# ── worktree.useRelativePaths in my clone's config ──
# git 2.48 and later would write relative links, which upgrade the clone's repositoryformatversion and set
# extensions.relativeWorktrees in its config. The review's worktree gets absolute links; the config stays as it was.
relc="$t/rel/r"
git clone -q "$url" "$relc"
git -C "$relc" config worktree.useRelativePaths true
rel_config=$(cksum <"$relc/.git/config")
PR_STATE_DIR="$t/state/rel/7"
fetch_pr "$relc" "$url" h/o/r/7 main
review_worktree "$relc" h/o/r/7 feat/x "$head2" 2>"$t/err"
check "relative paths: round 1, my clone's config is unchanged" "$(cksum <"$relc/.git/config")" "$rel_config"
review_worktree "$relc" h/o/r/7 feat/x "$head2" 2>"$t/err" && rc=0 || rc=$?
check "relative paths: round 2 reuses the worktree" "$rc $WORKTREE_DIR $(cat "$t/err")" "0 $t/rel/r.reviews/h/o/r/feat-x/7 "
check "relative paths: round 2, my clone's config is unchanged" "$(cksum <"$relc/.git/config")" "$rel_config"
# A worktree made with relative links (registered, its gitdir backlink relative to the clone's worktrees/<id>) is the
# PR's when it is the saved one. git 2.48 and later only.
if [[ $(git -C "$relc" worktree add -h 2>&1 || true) == *relative-paths* ]]; then
	relw="$t/rel/r.reviews/h/o/r/mine/8"
	mkdir -p "$(dirname "$relw")"
	git -C "$relc" worktree add -q --relative-paths --detach "$relw" "$head1"
	check "relative paths: the user's worktree has a relative backlink" \
		"$(cut -c1-3 "$(git -C "$relw" rev-parse --git-dir)/gitdir")" "../"
	PR_STATE_DIR="$t/state/rel/8"
	pr_json_set worktree "$relw"
	review_worktree "$relc" h/o/r/8 mine "$head2" 2>"$t/err" && rc=0 || rc=$?
	check "relative paths: a relative worktree that is the saved one is reused" \
		"$rc $WORKTREE_DIR $(git -C "$relw" rev-parse HEAD) $(cat "$t/err")" "0 $relw $head2 "
else
	echo "skip relative paths: a worktree with relative links needs git 2.48 or later"
fi

# ── core.fsmonitor in my clone's config: a hook git runs to list changed files ──
# core.hooksPath does not turn it off; the run's git does (core.fsmonitor=false), through worktree add, the dirty
# check, the reset and the clean.
fsc="$t/fsmon/r"
git clone -q "$url" "$fsc"
printf '#!/bin/sh\ntouch "%s/fsmonitor-ran"\nexit 1\n' "$t" >"$t/fsmon/hook"
chmod +x "$t/fsmon/hook"
git -C "$fsc" config core.fsmonitor "$t/fsmon/hook"
PR_STATE_DIR="$t/state/fsmon/7"
fetch_pr "$fsc" "$url" h/o/r/7 main
review_worktree "$fsc" h/o/r/7 feat/x "$head1" 2>"$t/err"
echo junk >"$WORKTREE_DIR/untracked"
review_worktree "$fsc" h/o/r/7 feat/x "$head2" 2>"$t/err"
check "fsmonitor: never ran (worktree made, then reset)" \
	"$(git -C "$WORKTREE_DIR" -c core.fsmonitor=false rev-parse HEAD) $([[ -e "$t/fsmonitor-ran" ]] && echo ran || echo no)" "$head2 no"
git -C "$WORKTREE_DIR" status --porcelain >/dev/null
check "fsmonitor: control: plain git status runs it" "$([[ -e "$t/fsmonitor-ran" ]] && echo ran || echo no)" ran

# ── automatic maintenance never runs: an offline worktree keeps its registration ──
# A clone above its auto-gc threshold (more packs than gc.autoPackLimit=1, gc in the foreground), with a worktree on a
# volume that is not mounted whose index is older than gc.worktreePruneExpire (3 months): `gc --auto`, which a fetch
# starts, would prune it.
gcc="$t/gc/r"
git clone -q "$url" "$gcc"
git -C "$gcc" config gc.autoPackLimit 1
git -C "$gcc" config gc.autoDetach false
git -C "$gcc" config maintenance.autoDetach false
git -C "$gcc" worktree add -q --detach "$t/gc/offline" HEAD
offline_admin=$(git -C "$t/gc/offline" rev-parse --git-dir)
rm -rf "$t/gc/offline"
packs=0
over_threshold() { # two more packs, and the offline worktree's index old again
	local _
	for _ in 1 2; do
		packs=$((packs + 1))
		echo "pack $packs" | git -C "$gcc" hash-object -w --stdin |
			git -C "$gcc" pack-objects -q "$gcc/.git/objects/pack/pack" >/dev/null
	done
	touch -t 200001010000 "$offline_admin/index"
}
offline() { # registered or pruned
	if [[ -d "$offline_admin" ]] && grep -qxF "worktree $t/gc/offline" <<<"$(git -C "$gcc" worktree list --porcelain)"; then
		echo registered
	else
		echo pruned
	fi
}
over_threshold
fetch_pr "$gcc" "$url" h/o/r/7 main
check "auto-maintenance: fetch_pr leaves the offline worktree registered" "$(offline)" registered
over_threshold
PR_STATE_DIR="$t/state/gc/7"
review_worktree "$gcc" h/o/r/7 feat/x "$(git -C "$gcc" rev-parse refs/pr-review/h/o/r/7/head)" 2>"$t/err"
check "auto-maintenance: review_worktree leaves it registered" "$(offline)" registered
# The fetch by SHA of a previous head the clone lacks.
git -C "$seed" commit -q --allow-empty -m gone
gone=$(git -C "$seed" rev-parse HEAD)
git -C "$seed" push -q "$t/remote.git" HEAD:refs/pull/70/head
git -C "$seed" reset -q --hard HEAD^
over_threshold
check "auto-maintenance: delta_find fetches the missing commit" "$(DELTA_REMOTE=$url delta_find "$WORKTREE_DIR" "$gone")" "$gone"
check "auto-maintenance: delta_find leaves it registered" "$(offline)" registered
over_threshold
git -C "$gcc" fetch -q "$url" main
check "auto-maintenance: control: a plain fetch prunes it" "$(offline)" pruned

# ── --fresh ──
fresh_checkout "$t/fresh" "$url" h/o/r/7 main
check "fresh: detached at the PR head" "$(git -C "$t/fresh" rev-parse HEAD) $(git -C "$t/fresh" symbolic-ref -q HEAD || echo detached)" "$head2 detached"
check "fresh: refs/pr-review/h/o/r/7/base" "$(git -C "$t/fresh" rev-parse refs/pr-review/h/o/r/7/base)" "$base2"
check "fresh: review_base" "$(review_base "$t/fresh" h/o/r/7)" "$base2"
check "fresh: no .reviews folder" "$([[ -e "$t/fresh.reviews" ]] && echo there || echo none)" none
exit "$fail"
