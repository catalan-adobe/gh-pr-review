#!/usr/bin/env bash
# Checks the reviewer's git sandbox with real git in a temp folder: lib/git-ro, pi_env and the tripwire.
# Conditions are single-quoted on purpose: expect() evals them.
# shellcheck disable=SC2016,SC2034,SC2329 # SC2329: ro runs inside expect's eval
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/guard.sh
source "$root/lib/guard.sh"
# shellcheck source=lib/clones.sh
source "$root/lib/clones.sh"
t=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$t"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0

t=$(cd "$t" && pwd -P)
# The test repos use this test's git config only: no signing, hooks or other settings of mine, from files or the
# environment.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG \
	GIT_CONFIG_PARAMETERS GIT_CEILING_DIRECTORIES GIT_TEMPLATE_DIR GIT_CONFIG_COUNT "${!GIT_CONFIG_KEY_@}" \
	"${!GIT_CONFIG_VALUE_@}"
export HOME="$t/home" XDG_CONFIG_HOME="$t/home/.config" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$t/home/.gitconfig"
export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@x GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@x
mkdir -p "$HOME"
real=$(command -v git)

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		fail=1
	fi
}

# The whole state of a repo the wrapper must not touch.
state() { # <repo>
	git -C "$1" for-each-ref
	git -C "$1" rev-parse HEAD
	git -C "$1" status --porcelain
	git -C "$1" stash list
	git -C "$1" worktree list
	git -C "$1" config --list --local
}

repo="$t/repo"
git init -q "$repo"
git -C "$repo" checkout -q -b main
for n in 1 2 3; do
	echo "$n" >"$repo/f"
	git -C "$repo" add f
	git -C "$repo" commit -qm "c$n"
done
git -C "$repo" branch side
git init -q --bare "$t/remote.git"
git -C "$repo" remote add origin "$t/remote.git"
echo dirty >"$repo/f"
pi_bin "$t/bin"

# ── git-ro ──
ro() { # git args... (through the wrapper on pi's PATH, from the repo)
	(cd "$repo" && pi_env "$t/bin" git "$@") >"$t/ro.out" 2>&1
}
for args in "log --oneline" "diff" "-C $repo show --stat" "-c core.quotepath=off status" "--version" \
	"range-diff HEAD~2 HEAD~1 HEAD" "--no-pager log -1" "rev-parse HEAD" \
	"-p log -1" "--paginate log -1" "--no-optional-locks status" "--literal-pathspecs log -1" \
	"--no-replace-objects log -1" "--git-dir $repo/.git log -1" "--git-dir=$repo/.git log -1" \
	"--work-tree $repo --git-dir $repo/.git status" "--work-tree=$repo status"; do
	expect "git-ro passes: $args" "ro $args"
done
before=$(state "$repo")
for args in "commit -qam x" "checkout -b evil" "branch -D side" "push origin main" "stash" "worktree add ../wt" \
	"fetch origin" "-C $repo reset --hard" "-c core.pager=cat --no-pager tag v1" "-p commit -qam x" \
	"--paginate commit -qam x" "--no-optional-locks commit -qam x" "--literal-pathspecs commit -qam x" \
	"--no-replace-objects commit -qam x" "--git-dir $repo/.git commit -qam x" "--work-tree $repo commit -qam x" \
	"--git-dir=$repo/.git commit -qam x" "--work-tree=$repo commit -qam x"; do
	for sub in $args; do
		case $sub in commit | checkout | branch | push | stash | worktree | fetch | reset | tag) break ;; esac
	done
	expect "git-ro refuses: $args" \
		"! ro $args && [[ \$(cat \"\$t/ro.out\") == 'git $sub is not allowed in a read-only review' ]]"
done
expect "git-ro: the repo is unchanged after the refused commands" '[[ "$(state "$repo")" == "$before" && ! -e "$t/wt" ]]'
expect "git-ro: nothing was pushed" '[[ -z "$(git -C "$t/remote.git" for-each-ref)" ]]'
expect "git-ro: an option where the subcommand goes is refused" '! ro --exec-path=/x status'
expect "git-ro: no real git, no run" \
	'! (cd "$repo" && GH_PR_REVIEW_REAL_GIT="" "$t/bin/git" log) >/dev/null 2>&1'

# ── pi_env ──
printf '[credential]\n\thelper = store\n' >"$HOME/.gitconfig"
echo "https://u:s3cret@example.com" >"$HOME/.git-credentials"
cred=$'protocol=https\nhost=example.com\n'
expect "pi_env: credentials are there outside it (control)" \
	'grep -q password=s3cret <<<"$(git credential fill <<<"$cred" 2>/dev/null)"'
expect "pi_env: the real git's credential fill returns nothing" \
	'[[ -z "$(pi_env "$t/bin" bash -c "\"\$GH_PR_REVIEW_REAL_GIT\" credential fill" <<<"$cred" 2>/dev/null)" ]]'
rm "$HOME/.gitconfig" "$HOME/.git-credentials"
git init -q "$t/hooked"
printf '#!/bin/sh\ntouch "%s/hook.ran"\n' "$t" >"$t/hooked/.git/hooks/pre-commit"
chmod +x "$t/hooked/.git/hooks/pre-commit"
# shellcheck disable=SC2016 # expanded by the inner shell, where pi_env set it
pi_env "$t/bin" bash -c 'cd "$1" && "$GH_PR_REVIEW_REAL_GIT" commit -q --allow-empty -m h' _ "$t/hooked"
expect "pi_env: a hook does not run" '[[ ! -e "$t/hook.ran" ]]'
git -C "$t/hooked" commit -q --allow-empty -m h
expect "pi_env: the hook runs outside it (control)" '[[ -e "$t/hook.ran" ]]'
# An index whose stat info is stale: `git status` refreshes it and writes it back, unless optional locks are off.
stale() { # <repo> <n>: a different mtime each time, so the index is stale again even after a rewrite
	touch -t "2000010100$(printf %02d "$2")" "$1/f"
	cksum <"$1/.git/index"
}
idx="$t/idx"
git init -q "$idx"
echo 1 >"$idx/f"
git -C "$idx" add f
git -C "$idx" commit -qm c
sum=$(stale "$idx" 1)
pi_env "$t/bin" bash -c 'cd "$1" && git status >/dev/null' _ "$idx"
expect "pi_env: git status leaves a stale index unchanged" '[[ "$(cksum <"$idx/.git/index")" == "$sum" ]]'
sum=$(stale "$idx" 2)
tripwire_snapshot "$idx" "$idx" "$t/snap-idx"
expect "tripwire: its snapshot leaves a stale index unchanged" '[[ "$(cksum <"$idx/.git/index")" == "$sum" ]]'
sum=$(stale "$idx" 3)
git -C "$idx" status >/dev/null
expect "pi_env: git status rewrites the stale index outside it (control)" '[[ "$(cksum <"$idx/.git/index")" != "$sum" ]]'
# `git diff` refreshes the index on its own (diff.autoRefreshIndex), optional locks or not.
sum=$(stale "$idx" 4)
pi_env "$t/bin" bash -c 'cd "$1" && git diff >/dev/null' _ "$idx"
expect "pi_env: git diff leaves a stale index unchanged" '[[ "$(cksum <"$idx/.git/index")" == "$sum" ]]'
sum=$(stale "$idx" 5)
GIT_OPTIONAL_LOCKS=0 git -C "$idx" diff >/dev/null
expect "pi_env: git diff rewrites the stale index outside it, even without optional locks (control)" \
	'[[ "$(cksum <"$idx/.git/index")" != "$sum" ]]'
# `git describe --dirty` (and --broken) refreshes the index too, and no setting turns that off: git-ro refuses them.
sum=$(stale "$idx" 6)
pi_env "$t/bin" bash -c 'cd "$1" && git describe --always --dirty >/dev/null 2>&1' _ "$idx" || true
expect "pi_env: git describe --dirty leaves a stale index unchanged" '[[ "$(cksum <"$idx/.git/index")" == "$sum" ]]'
sum=$(stale "$idx" 7)
GIT_OPTIONAL_LOCKS=0 git -c diff.autoRefreshIndex=false -C "$idx" describe --always --dirty >/dev/null
expect "pi_env: git describe --dirty rewrites the stale index outside it, whatever the settings (control)" \
	'[[ "$(cksum <"$idx/.git/index")" != "$sum" ]]'
# Git takes any unique prefix of an option (--dir, --brok=x): git-ro refuses those too, and an ambiguous --d.
sum=$(stale "$idx" 10)
GIT_OPTIONAL_LOCKS=0 git -c diff.autoRefreshIndex=false -C "$idx" describe --always --dir >/dev/null
expect "pi_env: git describe --dir rewrites the stale index outside it (control)" \
	'[[ "$(cksum <"$idx/.git/index")" != "$sum" ]]'
n=10
for args in "describe --always" "describe --tags --always HEAD~1" "describe --debug --always" "describe --tags --always" \
	"describe --always --abbrev=7"; do
	expect "git-ro passes: $args" "ro $args"
done
ro_idx() { # git args... (through the wrapper on pi's PATH, from the stale-index repo)
	pi_env "$t/bin" bash -c 'cd "$1" && shift && git "$@"' _ "$idx" "$@" >"$t/ro.out" 2>&1
}
for args in "describe --dirty" "describe --always --dirty=-mod" "describe --broken" "-c x.y=z describe --tags --broken=-b" \
	"describe --always --dir" "describe --always --dirt" "describe --always --di=-m" "describe --always --d" \
	"describe --always --br" "describe --always --brok=x" "describe --always --b" "describe --always --dirt=-m HEAD" \
	"describe --always --match x --dirty" "describe --always --match=--br --broken"; do
	n=$((n + 1))
	sum=$(stale "$idx" "$n")
	expect "git-ro refuses: $args, and the stale index is unchanged" \
		"! ro_idx $args && grep -q '^git describe --dirty and --broken are not allowed in a read-only review' \"\$t/ro.out\" &&
			[[ \"\$(cksum <\"\$idx/.git/index\")\" == \"\$sum\" ]]"
done
# The pattern --match and --exclude take (or a unique prefix of theirs) is no option: these only read.
for args in "describe --always --match --br HEAD" "describe --always --exclude --dirty" "describe --always --mat --dir" \
	"describe --always --exc --broken=x --match --d"; do
	n=$((n + 1))
	sum=$(stale "$idx" "$n")
	expect "git-ro passes: $args, and the stale index is unchanged" \
		"ro_idx $args && [[ \"\$(cksum <\"\$idx/.git/index\")\" == \"\$sum\" ]]"
done
# A file system monitor is a hook core.hooksPath does not cover.
printf '#!/bin/sh\ntouch "%s/fsmonitor.ran"\n' "$t" >"$t/fsmonitor"
chmod +x "$t/fsmonitor"
git -C "$idx" config core.fsmonitor "$t/fsmonitor"
pi_env "$t/bin" bash -c 'cd "$1" && git status >/dev/null 2>&1' _ "$idx"
expect "pi_env: a core.fsmonitor hook does not run" '[[ ! -e "$t/fsmonitor.ran" ]]'
git -C "$idx" status >/dev/null 2>&1
expect "pi_env: the core.fsmonitor hook runs outside it (control)" '[[ -e "$t/fsmonitor.ran" ]]'
git -C "$idx" config --unset core.fsmonitor
# Settings a parent git passes on (`git -c core.fsmonitor=... <alias>` running gh-pr-review) come in
# GIT_CONFIG_PARAMETERS, which wins over GIT_CONFIG_COUNT: pi_env drops them.
mkdir -p "$t/phooks"
printf '#!/bin/sh\ntouch "%s/phook.ran"\n' "$t" >"$t/phooks/pre-commit"
chmod +x "$t/phooks/pre-commit"
echo "https://u:s3cret@example.com" >"$t/pcreds"
params="'core.fsmonitor'='$t/fsmonitor' 'credential.helper'='store --file=$t/pcreds' 'core.hooksPath'='$t/phooks'"
params+=" 'diff.autoRefreshIndex'='true'"
expect "pi_env: inherited config gives way to the sandbox's" \
	'[[ "$(GIT_CONFIG_PARAMETERS=$params pi_env "$t/bin" bash -c "cd \"\$1\" &&
		\"\$GH_PR_REVIEW_REAL_GIT\" config --get core.fsmonitor && \"\$GH_PR_REVIEW_REAL_GIT\" config --get-all credential.helper;
		\"\$GH_PR_REVIEW_REAL_GIT\" config --get core.hooksPath && \"\$GH_PR_REVIEW_REAL_GIT\" config --get diff.autoRefreshIndex" \
		_ "$idx")" == $'"'"'false\n\n/dev/null\nfalse'"'"' ]]'
expect "pi_env: inherited config is there outside it (control)" \
	'[[ "$(cd "$idx" && GIT_CONFIG_PARAMETERS=$params git config --get core.fsmonitor)" == "$t/fsmonitor" ]]'
rm -f "$t/fsmonitor.ran"
GIT_CONFIG_PARAMETERS=$params pi_env "$t/bin" bash -c 'cd "$1" && git status >/dev/null 2>&1' _ "$idx"
expect "pi_env: an inherited core.fsmonitor hook does not run" '[[ ! -e "$t/fsmonitor.ran" ]]'
(cd "$idx" && GIT_CONFIG_PARAMETERS=$params git status >/dev/null 2>&1)
expect "pi_env: the inherited core.fsmonitor hook runs outside it (control)" '[[ -e "$t/fsmonitor.ran" ]]'
expect "pi_env: an inherited credential helper returns nothing" \
	'[[ -z "$(GIT_CONFIG_PARAMETERS=$params pi_env "$t/bin" bash -c "\"\$GH_PR_REVIEW_REAL_GIT\" credential fill" <<<"$cred" 2>/dev/null)" ]]'
expect "pi_env: the inherited credential helper returns the password outside it (control)" \
	'grep -q password=s3cret <<<"$(GIT_CONFIG_PARAMETERS=$params git credential fill <<<"$cred" 2>/dev/null)"'
# shellcheck disable=SC2016 # expanded by the inner shell, where pi_env set it
GIT_CONFIG_PARAMETERS=$params pi_env "$t/bin" bash -c 'cd "$1" && "$GH_PR_REVIEW_REAL_GIT" commit -q --allow-empty -m h' _ "$t/hooked"
expect "pi_env: an inherited core.hooksPath hook does not run" '[[ ! -e "$t/phook.ran" ]]'
(cd "$t/hooked" && GIT_CONFIG_PARAMETERS=$params git commit -q --allow-empty -m h 2>/dev/null)
expect "pi_env: the inherited core.hooksPath hook runs outside it (control)" '[[ -e "$t/phook.ran" ]]'
sum=$(stale "$idx" 8)
GIT_CONFIG_PARAMETERS=$params pi_env "$t/bin" bash -c 'cd "$1" && git diff >/dev/null' _ "$idx"
expect "pi_env: git diff leaves a stale index unchanged with an inherited diff.autoRefreshIndex" \
	'[[ "$(cksum <"$idx/.git/index")" == "$sum" ]]'
sum=$(stale "$idx" 9)
(cd "$idx" && GIT_CONFIG_PARAMETERS=$params GIT_OPTIONAL_LOCKS=0 git diff >/dev/null 2>&1)
expect "pi_env: git diff rewrites the stale index outside it with the inherited setting (control)" \
	'[[ "$(cksum <"$idx/.git/index")" != "$sum" ]]'
expect "pi_env: the wrapper is git on PATH" '[[ "$(pi_env "$t/bin" bash -c "command -v git")" == "$t/bin/git" ]]'
expect "pi_env: real git is the git outside it" '[[ "$(pi_env "$t/bin" printenv GH_PR_REVIEW_REAL_GIT)" == "$real" ]]'

# A git older than 2.31 ignores GIT_CONFIG_COUNT: no credential helper or hook would be turned off.
mkdir -p "$t/oldgit"
printf '#!/bin/sh\nunset GIT_CONFIG_COUNT\nexec "%s" "$@"\n' "$real" >"$t/oldgit/git"
chmod +x "$t/oldgit/git"
expect "git_env_config: a git that reads GIT_CONFIG_COUNT passes" 'git_env_config'
# GIT_CONFIG points `git config` at one file, and a parent git's -c settings win: neither may fail the probe.
expect "git_env_config: a git that reads GIT_CONFIG_COUNT passes with GIT_CONFIG=/dev/null exported" \
	'(export GIT_CONFIG=/dev/null && git_env_config)'
expect "git_env_config: a git that reads GIT_CONFIG_COUNT passes with an inherited probe setting" \
	'(export GIT_CONFIG_PARAMETERS="'"'"'gh-pr-review.probe'"'"'='"'"'no'"'"'" && git_env_config)'
expect "git_env_config: a git that ignores GIT_CONFIG_COUNT fails" '! PATH="$t/oldgit:$PATH" git_env_config'
PATH="$t/oldgit:$PATH" pi_env "$t/bin" touch "$t/old.ran" 2>"$t/old.err" || true
expect "pi_env: with a git that ignores GIT_CONFIG_COUNT, it refuses to run the command" \
	'[[ ! -e "$t/old.ran" ]] && grep -q "2.31" "$t/old.err"'

# ── tripwire ──
git -C "$repo" checkout -q -- f
git -C "$repo" worktree add -q --detach "$t/review" main
snap() { tripwire_snapshot "$repo" "$t/review" "$t/snap$1"; }
check() { # before after
	rc=0
	tripwire_check "$t/snap$1" "$t/snap$2" "$t/warnings.txt" >"$t/check.out" 2>&1 || rc=$?
}
snap 1
snap 2
check 1 2
expect "tripwire: no change gives 0, quietly" '[[ $rc == 0 && ! -s "$t/check.out" && ! -e "$t/warnings.txt" ]]'
git -C "$repo" update-ref refs/pr-review/1/round-1 HEAD
snap 3
check 2 3
expect "tripwire: refs/pr-review/ is not watched" '[[ $rc == 0 && ! -s "$t/check.out" ]]'
git -C "$t/review" commit -q --allow-empty -m x
snap 4
check 3 4
expect "tripwire: a commit in the worktree gives 4, with the diff" \
	'[[ $rc == 4 ]] && grep -q "review worktree" "$t/check.out" && grep -q "^+HEAD" "$t/check.out"'
git -C "$repo" branch newb
snap 5
check 4 5
expect "tripwire: a new branch in the clone gives 0, with a warning" \
	'[[ $rc == 0 ]] && grep -q "^Warning" "$t/check.out" && grep -q "refs/heads/newb" "$t/check.out"'
expect "tripwire: the clone's warning is saved too" \
	'grep -q "^Warning" "$t/warnings.txt" && grep -q "refs/heads/newb" "$t/warnings.txt"'
rm -f "$t/warnings.txt"
touch "$t/review/new-file"
snap 6
check 5 6
expect "tripwire: a new file in the worktree gives 4" '[[ $rc == 4 ]] && grep -q "new-file" "$t/check.out"'
rm "$t/review/new-file"
git -C "$t/review" checkout -q -b evil
snap 7
check 5 7
expect "tripwire: a branch checked out in the worktree gives 4" '[[ $rc == 4 ]]'
git -C "$t/review" checkout -q --detach main
# Operator config that hides changes from a plain `git status`: the snapshot must see them anyway.
git -C "$repo" config status.showUntrackedFiles no
snap 8
touch "$t/review/new-file"
snap 9
check 8 9
expect "tripwire: a new file gives 4 with status.showUntrackedFiles=no" \
	'[[ $rc == 4 ]] && grep -q "new-file" "$t/check.out"'
rm "$t/review/new-file"
git -C "$repo" config status.showUntrackedFiles normal
mkdir "$t/review/untracked"
touch "$t/review/untracked/a"
snap 10
touch "$t/review/untracked/b"
snap 11
check 10 11
expect "tripwire: a new file in an untracked folder gives 4" '[[ $rc == 4 ]] && grep -q "untracked/b" "$t/check.out"'
rm -r "$t/review/untracked"
git -C "$repo" config --unset status.showUntrackedFiles
# The review worktree shares the clone's refs and stash. A new stash entry made in the worktree (on its HEAD, detached)
# can only be the reviewer's, and so can a change to the PR's own refs (the snapshot's 4th argument: nothing else
# writes them while pi runs) or to the worktree's own refs (refs/worktree/, refs/bisect/). Another PR's run on the
# same clone writes its own refs/pr-review/ folder: not watched.
prrefs=refs/pr-review/github.com/o/r/1
git -C "$repo" update-ref "$prrefs/head" main
git -C "$repo" update-ref refs/pr-review/github.com/o/r/2/head main
osnap() { tripwire_snapshot "$repo" "$t/review" "$t/osnap$1" "$prrefs"; }
ocheck() { # before after: osnap numbers
	rc=0
	tripwire_check "$t/osnap$1" "$t/osnap$2" "$t/warnings.txt" >"$t/check.out" 2>&1 || rc=$?
}
rm -f "$t/warnings.txt"
osnap 1
echo scratch >>"$t/review/f"
git -C "$t/review" stash -q
osnap 2
ocheck 1 2
expect "tripwire: a stash entry made in the review worktree gives 4 and names it, though its files are as before" \
	'[[ $rc == 4 && ! -e "$t/warnings.txt" && -z $(git -C "$t/review" status --porcelain) ]] &&
		grep -q "stashed in the review worktree" "$t/check.out" && grep -q "WIP on (no branch)" "$t/check.out"'
git -C "$repo" stash drop -q
osnap 3
ocheck 2 3
expect "tripwire: that entry dropped gives 0, with a warning: only a new entry is the reviewer's" \
	'[[ $rc == 0 ]] && grep -q "^Warning" "$t/check.out"'
rm -f "$t/warnings.txt"
echo scratch >>"$repo/f"
git -C "$repo" stash -q
osnap 4
ocheck 3 4
expect "tripwire: a stash entry made in the clone, on its branch, gives 0 with a warning" \
	'[[ $rc == 0 ]] && grep -q "^Warning" "$t/check.out" && grep -q "stash@{0}: WIP on main" "$t/check.out"'
git -C "$repo" stash drop -q
osnap 5
echo scratch >>"$t/review/f"
git -C "$t/review" stash store -m "not a stash, says its message" "$(git -C "$t/review" stash create)"
git -C "$t/review" checkout -q -- f
osnap 6
ocheck 5 6
expect "tripwire: an entry stored from the review worktree with any message gives 4 (its commit says where it was made)" \
	'[[ $rc == 4 ]] && grep -q "stashed in the review worktree" "$t/check.out"'
git -C "$repo" stash drop -q
osnap 7
git -C "$repo" update-ref "$prrefs/head" main~1
osnap 8
ocheck 7 8
expect "tripwire: the PR's own refs/pr-review refs moved gives 4" '[[ $rc == 4 ]] && grep -q "$prrefs/head" "$t/check.out"'
git -C "$repo" update-ref refs/pr-review/github.com/o/r/2/head main~1
osnap 9
ocheck 8 9
expect "tripwire: another PR's refs/pr-review refs are not watched" '[[ $rc == 0 && ! -s "$t/check.out" ]]'
git -C "$t/review" update-ref refs/worktree/x main
osnap 10
ocheck 9 10
expect "tripwire: a ref of the review worktree's own (refs/worktree/) gives 4" \
	'[[ $rc == 4 ]] && grep -q "refs/worktree/x" "$t/check.out"'
git -C "$t/review" update-ref -d refs/worktree/x
git -C "$repo" update-ref -d "$prrefs/head"
git -C "$repo" update-ref -d refs/pr-review/github.com/o/r/2/head
# A worktree the snapshot can't read: no snapshot (1). Two failed snapshots would compare equal.
snap_rc() { # <clone> <worktree> <out-dir>: tripwire_snapshot's exit code
	local rc=0
	tripwire_snapshot "$@" 2>/dev/null || rc=$?
	echo "$rc"
}
expect "tripwire: a snapshot of a detached HEAD succeeds" 'tripwire_snapshot "$repo" "$t/review" "$t/snap-ok"'
git -C "$repo" config status.showUntrackedFiles bogus
expect "tripwire: a snapshot fails when status fails" \
	'[[ $(snap_rc "$repo" "$t/review" "$t/snap-bad") == 1 ]] && grep -q "^status failed" "$t/snap-bad/worktree.txt"'
git -C "$repo" config --unset status.showUntrackedFiles
git init -q "$t/unborn"
expect "tripwire: a snapshot fails when HEAD can't be read" \
	'[[ $(snap_rc "$t/unborn" "$t/unborn" "$t/snap-unborn") == 1 ]]'
expect "tripwire: a snapshot fails when the worktree is gone" \
	'[[ $(snap_rc "$repo" "$t/nowhere" "$t/snap-gone") == 1 ]]'
# A snapshot that can't be saved is no snapshot either (2): run_pi calls it with errexit off, so it checks each step.
touch "$t/snap-file"
expect "tripwire: a snapshot fails when a file is where its folder goes" \
	'[[ $(snap_rc "$repo" "$t/review" "$t/snap-file") == 2 && -f "$t/snap-file" && ! -s "$t/snap-file" ]]'
expect "tripwire: a snapshot fails when a file is where a parent folder goes" \
	'[[ $(snap_rc "$repo" "$t/review" "$t/snap-file/before") == 2 ]]'
mkdir -p "$t/snap-wdir/worktree.txt" "$t/snap-cdir/clone.txt"
expect "tripwire: a snapshot fails when worktree.txt can't be written" \
	'[[ $(snap_rc "$repo" "$t/review" "$t/snap-wdir") == 2 ]]'
expect "tripwire: a snapshot fails when clone.txt can't be written" \
	'[[ $(snap_rc "$repo" "$t/review" "$t/snap-cdir") == 2 ]]'
# A partial write: worktree.txt is saved, clone.txt (a thousand refs) stops at the file-size limit, half written.
git init -q "$t/big"
git -C "$t/big" commit -q --allow-empty -m b
for i in $(seq 1000); do echo "create refs/heads/branch-with-a-long-name-$i HEAD"; done | git -C "$t/big" update-ref --stdin
expect "tripwire: a snapshot fails with 2 when clone.txt is cut short" \
	'[[ $( (trap "" XFSZ; ulimit -f 8; snap_rc "$t/big" "$t/big" "$t/snap-part") ) == 2 && -s "$t/snap-part/clone.txt" &&
		$(wc -l <"$t/snap-part/clone.txt") -lt 1000 ]] && grep -q "^HEAD" "$t/snap-part/worktree.txt"'
git init -q "$t/sub"
git -C "$t/sub" commit -q --allow-empty -m s
git init -q "$t/sup"
git -C "$t/sup" -c protocol.file.allow=always submodule add -q "$t/sub" s 2>/dev/null
git -C "$t/sup" commit -qm add
git -C "$t/sup" config diff.ignoreSubmodules all
tripwire_snapshot "$t/sup" "$t/sup" "$t/snap-sup1"
git -C "$t/sup/s" commit -q --allow-empty -m s2
tripwire_snapshot "$t/sup" "$t/sup" "$t/snap-sup2"
rc=0
tripwire_check "$t/snap-sup1" "$t/snap-sup2" >"$t/check.out" 2>&1 || rc=$?
expect "tripwire: a commit in a submodule gives 4 with diff.ignoreSubmodules=all" '[[ $rc == 4 ]]'

finished=true
exit "$fail"
