#!/usr/bin/env bash
# Checks `gh pr-review gc` with real git and a stub gh. The PRs' refs, review worktrees and pr.json are made by the
# run's own functions (fetch_pr, review_worktree, mark_round). No network: https://h/o/r.git and https://h/o/s.git
# point at local bare repos through url.<path>.insteadOf.
# GH_PR_REVIEW_TEST_BASH: the bash that runs the extension (default: bash from PATH), as in tests/flow.sh.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
ext_bash=${GH_PR_REVIEW_TEST_BASH:-bash}
[[ "$ext_bash" != */* || "$ext_bash" == /* ]] || ext_bash="$PWD/$ext_bash"
for lib in config state clones worktree delta; do
	# shellcheck source=/dev/null
	source "$root/lib/$lib.sh"
done
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
t=$(cd "$t" && pwd -P)
# Git settings from this test only, as tests/worktree.sh sets them.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
	GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT \
	"${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}" GIT_NO_REPLACE_OBJECTS
export HOME="$t/home" XDG_STATE_HOME="$t/state" XDG_CONFIG_HOME="$t/config" XDG_CACHE_HOME="$t/cache"
export GIT_CONFIG_GLOBAL="$t/home/.gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="url.file://$t/remote.git.insteadOf" GIT_CONFIG_VALUE_0=https://h/o/r.git
export GIT_CONFIG_KEY_1="url.file://$t/remote-s.git.insteadOf" GIT_CONFIG_VALUE_1=https://h/o/s.git
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_2="url.file://$t/remote.git.insteadOf" GIT_CONFIG_VALUE_2=https://h/o/.github.git
unset GH_PR_REVIEW_STATE GH_USER GH_TOKEN GITHUB_TOKEN GH_PR_REVIEW_USER DELTA_REMOTE
mkdir -p "$HOME" "$t/bin" "$t/gh"
fail=0
states="$XDG_STATE_HOME/gh-pr-review"

check() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

# gh: `auth token --user <login>` knows alice, bob and carol. `pr view <N> --repo h/<owner>/<repo> --json state …`
# prints the state in $t/gh/<owner>_<repo>_<N>, and fails when there is none. Each call is logged with its GH_TOKEN.
cat >"$t/bin/gh" <<S
#!/usr/bin/env bash
echo "\${GH_TOKEN:--}|\$*" >>"$t/gh.log"
case "\$*" in
"auth token --user "*)
	case "\${*: -1}" in
	alice | bob | carol) echo "token-\${*: -1}" ;;
	*) echo "no account \${*: -1}" >&2; exit 1 ;;
	esac ;;
"pr view "*)
	f="$t/gh/\$(tr / _ <<<"\${5#*/}")_\$3"
	if [[ ! -f "\$f" ]]; then
		echo "GraphQL: Could not resolve to a PullRequest with the number of \$3. (repository.pullRequest)" >&2
		exit 1
	fi
	cat "\$f" ;;
*) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
S
chmod +x "$t/bin/gh"
export PATH="$t/bin:$PATH"
pr_state() { # <owner/repo> <N> <state>
	echo "$3" >"$t/gh/${1//\//_}_$2"
}

# ── remotes with refs/pull/<N>/head, a clone of r with my own work, and a cache clone of s ──
seed="$t/seed"
git init -q -b main "$seed"
echo one >"$seed/f"
git -C "$seed" add f
git -C "$seed" commit -q -m one
git init -q --bare -b main "$t/remote.git"
git init -q --bare -b main "$t/remote-s.git"
for n in 1 2 4 5 6 9 11 12 14 23 24 25 26 27 28 29 30 47 56 57 58; do
	git -C "$seed" checkout -q -b "b$n" main
	echo "$n" >>"$seed/f"
	git -C "$seed" commit -q -am "pr $n"
	git -C "$seed" push -q "$t/remote.git" "b$n:refs/pull/$n/head"
	git -C "$seed" push -q "$t/remote-s.git" "b$n:refs/pull/$n/head"
done
# 48 and 49: a head that tracks a file named pid holding a live PID (this test's), and ignores build/.
git -C "$seed" checkout -q -b b48 main
mkdir "$seed/fixtures"
echo "$$" >"$seed/fixtures/pid"
echo build/ >"$seed/.gitignore"
git -C "$seed" add fixtures/pid .gitignore
git -C "$seed" commit -q -m "pr 48"
git -C "$seed" push -q "$t/remote.git" b48:refs/pull/48/head b48:refs/pull/49/head
git -C "$seed" checkout -q main
git -C "$seed" push -q "$t/remote.git" main
git -C "$seed" push -q "$t/remote-s.git" main

clone="$t/repos/r"
git clone -q https://h/o/r.git "$clone"
git -C "$clone" branch -q mine
echo local >"$clone/scratch"
git -C "$clone" worktree add -q -b feature "$t/repos/r-feature" main
# A worktree of mine on a volume that is not mounted: registered, its folder gone. gc must not prune it.
git -C "$clone" worktree add -q --detach "$t/offline" main
offline_admin=$(git -C "$t/offline" rev-parse --absolute-git-dir)
rm -rf "$t/offline"
cache="$XDG_CACHE_HOME/gh-pr-review/clones/h/o/s"
mkdir -p "$(dirname "$cache")"
git clone -q --bare https://h/o/s.git "$cache"

make_pr() { # <clone> <owner/repo> <N> <head-branch> [<user>]: a PR as a review run leaves it, round 1 posted
	local key="h/$2/$3" sha
	PR_STATE_DIR="$states/h/$2/$3"
	# shellcheck disable=SC2034 # read by review_worktree, which saves it in pr.json
	GH_USER=${5:-}
	fetch_pr "$1" "https://h/$2.git" "$key" main
	sha=$(git -C "$1" rev-parse "$(pr_refs "$key")/head")
	review_worktree "$1" "$key" "$4" "$sha" 2>/dev/null
	mark_round "$1" "$key" 1 "$sha"
	mkdir -p "$PR_STATE_DIR/round-1"
	echo review >"$PR_STATE_DIR/round-1/review.md"
}
refs_of() { # <clone> <owner/repo> <N>
	git -C "$1" for-each-ref --format='%(refname)' "refs/pr-review/h/$2/$3" | sed 's|.*/||' | tr '\n' ' '
}
registered() { # <clone> <path>
	if git -C "$1" worktree list --porcelain | grep -qxF "worktree $2"; then echo registered; else echo none; fi
}
there() { # <path>
	if [[ -e "$1" || -L "$1" ]]; then echo there; else echo gone; fi
}

# 1: merged, pr.json's account alice.
make_pr "$clone" o/r 1 feat/one alice
wt1=$WORKTREE_DIR
pr_state o/r 1 MERGED
# 2: open.
make_pr "$clone" o/r 2 feat/two
wt2=$WORKTREE_DIR
pr_state o/r 2 OPEN
# 3: closed, reviewed with --fresh only: a pr.json without clone or worktree.
mkdir -p "$states/h/o/r/3/preview-20260101T000000/repo"
echo '{"user":""}' >"$states/h/o/r/3/pr.json"
pr_state o/r 3 CLOSED
# 4: its state can't be read.
make_pr "$clone" o/r 4 feat/four
wt4=$WORKTREE_DIR
# 5: merged, but what is at its worktree path now is a folder of mine, not a worktree.
make_pr "$clone" o/r 5 feat/five
wt5=$WORKTREE_DIR
git -C "$clone" worktree remove --force "$wt5"
mkdir -p "$wt5"
echo mine >"$wt5/mine.txt"
pr_state o/r 5 MERGED
# 6: merged, a review of it running (its PR lock held by a live process: this one).
make_pr "$clone" o/r 6 feat/six
wt6=$WORKTREE_DIR
mkdir "$states/h/o/r/6/lock"
echo "$$" >"$states/h/o/r/6/lock/pid"
pr_state o/r 6 MERGED
# 11: merged, a review of it running from another state folder (the clone's lock held).
make_pr "$clone" o/r 11 feat/eleven
wt11=$WORKTREE_DIR
mkdir -p "$clone.reviews/.locks/h/o/r/11"
echo "$$" >"$clone.reviews/.locks/h/o/r/11/pid"
pr_state o/r 11 MERGED
# 12: closed, its worktree folder deleted outside git: the clone still lists it.
make_pr "$clone" o/r 12 feat/twelve
wt12=$WORKTREE_DIR
rm -rf "$wt12"
pr_state o/r 12 CLOSED
# 9: merged, in the cache clone of h/o/s (bare), the only PR there.
make_pr "$cache" o/s 9 feat/nine
wt9=$WORKTREE_DIR
pr_state o/s 9 MERGED
# h/o/.github/1: merged, a repo whose name starts with a dot.
make_pr "$clone" o/.github 1 feat/dot
wtdot=$WORKTREE_DIR
pr_state o/.github 1 MERGED
# 13: merged, its pr.json naming a worktree of my clone that is not the tool's: mine, on my branch feature.
mkdir -p "$states/h/o/r/13"
jq -n --arg c "$clone" --arg w "$t/repos/r-feature" '{clone: $c, worktree: $w, user: ""}' >"$states/h/o/r/13/pr.json"
pr_state o/r 13 MERGED
# 14: merged, in another clone whose .reviews has become a symlink to a folder elsewhere.
clone2="$t/repos/q"
git clone -q https://h/o/r.git "$clone2"
make_pr "$clone2" o/r 14 feat/fourteen
wt14=$WORKTREE_DIR
mv "$clone2.reviews" "$t/elsewhere"
ln -s "$t/elsewhere" "$clone2.reviews"
pr_state o/r 14 MERGED
# h/x/y/7: closed, a --fresh run only, no pr.json: listed with --purge only.
mkdir -p "$states/h/x/y/7/run-20260101T000000"
pr_state x/y 7 CLOSED
# 8: closed, --fresh, and a file of mine in its state folder.
mkdir -p "$states/h/o/r/8/round-1"
echo '{}' >"$states/h/o/r/8/pr.json"
echo notes >"$states/h/o/r/8/notes.txt"
pr_state o/r 8 CLOSED
echo '{}' >"$states/clones.json"

check "fixture: worktree 1 is there" "$(there "$wt1")" there
check "fixture: the run marks the PR's folder with its key" "$(cat "$states/h/o/r/1/.gh-pr-review-pr" 2>&1)" h/o/r/1
check "fixture: refs of PR 1" "$(refs_of "$clone" o/r 1)" "base head round-1 round-1-base "
check "fixture: worktree 9 in the cache clone's .reviews" "$wt9" "$cache.reviews/h/o/s/feat-nine/9"
check "fixture: 12 is still registered" "$(registered "$clone" "$wt12")" registered
check "fixture: the refs of h/o/.github/1" "$(refs_of "$clone" o/%2Egithub 1)" "base head round-1 round-1-base "

snapshot() { # my clone: what gc must never change
	git -C "$clone" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/pr-review/' || true
	git -C "$clone" symbolic-ref HEAD
	git -C "$clone" status --porcelain
	git -C "$clone" config --local --list
	git -C "$clone" stash list
	git -C "$clone" worktree list --porcelain | grep '^worktree ' | grep -v '\.reviews/' || true
	ls "$offline_admin"
	git -C "$t/repos/r-feature" status --porcelain --branch
}
everything() { # every file, folder and ref the test made
	(cd "$t" && find . \( -path ./gh.log -o -path ./out -o -path ./err \) -prune -o -print | LC_ALL=C sort)
	git -C "$clone" for-each-ref --format='%(refname) %(objectname)'
	git -C "$clone" worktree list --porcelain
	git -C "$cache" for-each-ref --format='%(refname) %(objectname)'
	git -C "$cache" worktree list --porcelain
	git -C "$clone2" for-each-ref --format='%(refname) %(objectname)'
	git -C "$clone2" worktree list --porcelain
}
mine=$(snapshot)

rc=0
gc() { # [options]: runs gh pr-review gc; rc, out and err
	rc=0
	: >"$t/gh.log"
	"$ext_bash" "$root/gh-pr-review" gc "$@" >"$t/out" 2>"$t/err" || rc=$?
}
line() { # <PR label>: its line
	grep -F "$1: " "$t/out" || true
}

# ── --dry-run: nothing changes ──
all=$(everything)
GH_PR_REVIEW_USER=carol gc --dry-run
check "dry-run: exit 1 (a state that can't be read, a worktree that is not the tool's)" "$rc" 1
check "dry-run: nothing changed" "$(everything)" "$all"
check "dry-run: would remove 1's worktree and refs" "$(line 'h/o/r#1')" \
	"h/o/r#1: would remove (merged): the worktree $wt1, 4 refs"
check "dry-run: finds a repo whose name starts with a dot" "$(line 'h/o/.github#1')" \
	"h/o/.github#1: would remove (merged): the worktree $wtdot, 4 refs"
check "dry-run: keeps the open PR" "$(line 'h/o/r#2')" "h/o/r#2: kept (open)"
check "dry-run: says what it would leave" "$(line 'h/o/r#5')" \
	"h/o/r#5: failed (merged): the worktree $wt5 was left as it is: it is not a worktree of $clone"
check "dry-run: the total" "$(tail -1 "$t/out")" \
	"Dry run, nothing was changed. 13 PRs: 6 would be removed, 1 kept, 3 skipped, 3 failed."
check "dry-run: pr.json's account for 1" "$(grep -c '^token-alice|pr view 1 --repo h/o/r --json state' "$t/gh.log")" 1
check "dry-run: GH_PR_REVIEW_USER without one in pr.json" \
	"$(grep -c '^token-carol|pr view 2 --repo h/o/r' "$t/gh.log")" 1
check "dry-run: no line for a PR folder without pr.json" "$(line 'h/x/y#7')" ""

# ── -u overrides pr.json's account ──
gc --dry-run -u bob
check "-u: every state read as bob" "$(grep '|pr view' "$t/gh.log" | grep -vc '^token-bob|' || true)" 0
check "-u: 1 too" "$(grep -c '^token-bob|pr view 1 --repo h/o/r ' "$t/gh.log")" 1
gc --dry-run -u nobody
check "-u with an unknown login: exit 1" "$rc" 1
check "-u with an unknown login: skipped, with the reason" \
	"$(line 'h/o/r#1' | grep -c "skipped: could not read its state: .*nobody")" 1
check "-u with an unknown login: nothing changed" "$(everything)" "$all"

# ── gc ──
gc
check "gc: exit 1 (a state that can't be read, a worktree that is not the tool's)" "$rc" 1
check "gc: the line for 1" "$(line 'h/o/r#1')" "h/o/r#1: removed (merged): the worktree $wt1, 4 refs"
check "merged: its worktree is gone" "$(there "$wt1")" gone
check "merged: no longer registered" "$(registered "$clone" "$wt1")" none
check "merged: its refs and round pins are gone" "$(refs_of "$clone" o/r 1)" ""
check "merged: its emptied branch folder is gone" "$(there "$(dirname "$wt1")")" gone
check "merged: its clone lock is gone" "$(there "$clone.reviews/.locks/h/o/r/1")" gone
check "merged: its state folder stays (no --purge)" "$(there "$states/h/o/r/1/pr.json")" there
check "merged: its PR lock is released" "$(there "$states/h/o/r/1/lock")" gone
check "my clone: branches, HEAD, status, config, stash and other worktrees unchanged" "$(snapshot)" "$mine"
check "my clone: the offline worktree is still registered" "$(registered "$clone" "$t/offline")" registered
check "open: kept" "$(line 'h/o/r#2')" "h/o/r#2: kept (open)"
check "open: its worktree stays, clean" "$(there "$wt2/f") $(git -C "$wt2" status --porcelain)" "there "
check "open: its refs stay" "$(refs_of "$clone" o/r 2)" "base head round-1 round-1-base "
check "closed --fresh: nothing to remove" "$(line 'h/o/r#3')" "h/o/r#3: removed (closed): nothing to remove"
check "closed --fresh: its state folder stays" "$(there "$states/h/o/r/3/preview-20260101T000000/repo")" there
check "state can't be read: skipped, with the reason" "$(line 'h/o/r#4')" \
	"h/o/r#4: skipped: could not read its state: GraphQL: Could not resolve to a PullRequest with the number of 4. (repository.pullRequest)"
check "state can't be read: its worktree stays" "$(there "$wt4/f")" there
check "state can't be read: its refs stay" "$(refs_of "$clone" o/r 4)" "base head round-1 round-1-base "
check "not owned: left, with why" "$(line 'h/o/r#5')" \
	"h/o/r#5: failed (merged): the worktree $wt5 was left as it is: it is not a worktree of $clone"
check "not owned: its refs stay, for a later gc" "$(refs_of "$clone" o/r 5)" "base head round-1 round-1-base "
check "not owned: my folder is untouched" "$(ls -A "$wt5") $(cat "$wt5/mine.txt")" "mine.txt mine"
check "PR lock held: skipped" "$(line 'h/o/r#6')" "h/o/r#6: skipped (merged): a review of it is running (pid $$)"
check "PR lock held: its worktree and refs stay" "$(there "$wt6/f") $(refs_of "$clone" o/r 6)" \
	"there base head round-1 round-1-base "
check "PR lock held: the lock is untouched" "$(cat "$states/h/o/r/6/lock/pid")" "$$"
check "clone lock held: skipped" "$(line 'h/o/r#11')" "h/o/r#11: skipped (merged): a review of it is running (pid $$)"
check "clone lock held: its worktree and refs stay" "$(there "$wt11/f") $(refs_of "$clone" o/r 11)" \
	"there base head round-1 round-1-base "
check "clone lock held: the lock is untouched" "$(cat "$clone.reviews/.locks/h/o/r/11/pid")" "$$"
check "clone lock held: the PR lock is released" "$(there "$states/h/o/r/11/lock")" gone
check "folder deleted outside git: its registration removed" "$(line 'h/o/r#12')" \
	"h/o/r#12: removed (closed): the worktree $wt12 (its folder was already gone), 4 refs"
check "folder deleted outside git: no longer registered" "$(registered "$clone" "$wt12")" none
check "a repo whose name starts with a dot: removed" "$(line 'h/o/.github#1') $(refs_of "$clone" o/%2Egithub 1)" \
	"h/o/.github#1: removed (merged): the worktree $wtdot, 4 refs "
check "cache clone: its PR removed" "$(line 'h/o/s#9')" "h/o/s#9: removed (merged): the worktree $wt9, 4 refs"
check "cache clone: its .reviews folder, emptied, is gone" "$(there "$cache.reviews")" gone
check "cache clone: the cache clone stays" "$(git -C "$cache" rev-parse --is-bare-repository)" true
check "my clone's .reviews stays while it holds worktrees" "$(there "$clone.reviews/h/o/r")" there
check "my own worktree in pr.json: left, with why" "$(line 'h/o/r#13')" \
	"h/o/r#13: failed (merged): the worktree $t/repos/r-feature was left as it is: it is not where the run puts it ($clone.reviews/h/o/r/<branch>/13)"
check "my own worktree in pr.json: still there, on its branch" \
	"$(git -C "$t/repos/r-feature" symbolic-ref HEAD) $(registered "$clone" "$t/repos/r-feature")" \
	"refs/heads/feature registered"
check ".reviews a symlink: nothing removed, with why" "$(line 'h/o/r#14')" \
	"h/o/r#14: failed (merged): nothing was removed: $clone2.reviews is not this tool's folder: it is a symlink. Nothing was made or changed in it."
check ".reviews a symlink: the worktree and refs stay" \
	"$(there "$t/elsewhere/h/o/r/feat-fourteen/14/f") $(refs_of "$clone2" o/r 14)" \
	"there base head round-1 round-1-base "
check ".reviews a symlink: no lock made through it" "$(there "$t/elsewhere/.locks")" gone
check "gc: the total" "$(tail -1 "$t/out")" "13 PRs: 6 removed, 1 kept, 3 skipped, 3 failed."

# ── the failures resolved: exit 0 ──
pr_state o/r 4 OPEN
mv "$wt5" "$t/my-folder"
rm -rf "$states/h/o/r/13"
rm "$clone2.reviews"
mv "$t/elsewhere" "$clone2.reviews"
gc
check "resolved: exit 0 (kept, removed, and skipped while a review runs)" "$rc" 0
check "resolved: 5's refs go" "$(line 'h/o/r#5')" "h/o/r#5: removed (merged): 4 refs"
check "resolved: 4 kept" "$(line 'h/o/r#4')" "h/o/r#4: kept (open)"
check "resolved: 14 removed" "$(line 'h/o/r#14')" "h/o/r#14: removed (merged): the worktree $wt14, 4 refs"
check "resolved: 14's .reviews, emptied, is gone" "$(there "$clone2.reviews")" gone

# ── --purge ──
all=$(everything)
gc --purge --dry-run
check "purge dry-run: nothing changed" "$(everything)" "$all"
check "purge dry-run: would remove the state folder" "$(line 'h/o/r#3')" \
	"h/o/r#3: would remove (closed): the state folder $states/h/o/r/3"
check "purge dry-run: lists a PR folder without pr.json" "$(line 'h/x/y#7')" \
	"h/x/y#7: would remove (closed): the state folder $states/h/x/y/7"
gc --purge
check "purge: exit 0" "$rc" 0
for n in 1 3 5 12 14; do
	check "purge: state folder $n is gone" "$(there "$states/h/o/r/$n")" gone
done
check "purge: the cache clone's PR's state folder is gone, and its emptied parents" "$(there "$states/h/o/s")" gone
check "purge: a repo whose name starts with a dot: its state folder is gone" "$(there "$states/h/o/.github")" gone
check "purge: a folder without pr.json is gone, and its emptied parents" "$(there "$states/h/x")" gone
check "purge: the open PRs' folders stay" \
	"$(there "$states/h/o/r/2/round-1/review.md") $(there "$states/h/o/r/4/pr.json")" "there there"
check "purge: a PR with a review running stays" \
	"$(there "$states/h/o/r/6/round-1/review.md") $(cat "$states/h/o/r/6/lock/pid")" "there $$"
check "purge: the PR's marker goes with its folder" "$(there "$states/h/o/r/1/.gh-pr-review-pr")" gone
check "purge: a folder with a file of mine keeps it" "$(ls -A "$states/h/o/r/8")" notes.txt
check "purge: and says so" "$(line 'h/o/r#8' | grep -c "kept the state folder $states/h/o/r/8: it holds other files")" 1
check "purge: clones.json stays" "$(cat "$states/clones.json")" '{}'
check "purge: my clone unchanged" "$(snapshot)" "$mine"
check "purge: my folder untouched" "$(cat "$t/my-folder/mine.txt")" mine

# ── usage ──
gc --nope
check "an unknown option: exit 1" "$rc" 1
gc -h
check "-h: usage" "$(head -1 "$t/out")" "Usage: gh pr-review gc [--dry-run] [--purge] [-u <login>]"
rm -rf "$states"
gc
check "no state folder: exit 0" "$rc" 0
check "no state folder: says so" "$(cat "$t/out")" "No PRs in $states."

# ── scenarios, each in a state folder of its own (GH_PR_REVIEW_STATE) ──
scenario() { # <name>
	states="$t/$1"
	export GH_PR_REVIEW_STATE="$states"
	mkdir -p "$states"
}
fresh_pr() { # <owner/repo> <N> <state>: a PR folder as a --fresh run leaves it (pr.json without clone or worktree)
	mkdir -p "$states/h/$1/$2"
	echo '{"user":""}' >"$states/h/$1/$2/pr.json"
	pr_state "$1" "$2" "$3"
}
names() { # <dir>: what it holds, sorted, on one line
	(cd "$1" 2>/dev/null && find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ')
}

# --purge deletes what runs make, by name and type: run-<time>[-<n>] and preview-<time>[-<n>] folders, <n> 2 or more
# as run_dir_new writes it, round-<K> folders, pr.json and loop-check.md, the PR's marker, and the temporary files the
# run writes, .pr.json.tmp.<pid> and .loop-check.md.tmp.XXXXXX. Look-alikes stay; so do the temporary files of earlier
# versions (pr.json.<pid>, loop-check.md.XXXXXX), which a backup of mine may look like (loop-check.md.backup), named.
scenario s-names
fresh_pr o/r 21 CLOSED
d21="$states/h/o/r/21"
mkdir "$d21/run-20260101T000000" "$d21/run-20260101T000000-2" "$d21/run-20260101T000000-10" \
	"$d21/preview-20260102T030405" "$d21/round-12" "$d21/run-20260101T000000-1" "$d21/preview-20260101T000000-02"
echo review >"$d21/round-12/review.md"
echo mine >"$d21/run-20260101T000000-1/notes.md"
echo loop >"$d21/loop-check.md"
echo loop >"$d21/.loop-check.md.tmp.Ab3dE9"
echo '{}' >"$d21/.pr.json.tmp.4242"
echo loop >"$d21/loop-check.md.Ab3dE9"
echo mine >"$d21/loop-check.md.backup"
echo '{}' >"$d21/pr.json.4242"
echo mine >"$d21/round-notes.md"
echo mine >"$d21/pr.json.backup"
fresh_pr o/r 22 CLOSED
d22="$states/h/o/r/22"
mkdir -p "$d22/loop-check.md/sub" "$d22/run-latest" "$d22/preview-x" "$d22/round-0" "$d22/run-20260101T00000" "$t/target"
echo mine >"$d22/loop-check.md/sub/f"
echo mine >"$t/target/f"
ln -s "$t/target" "$d22/round-1"
echo mine >"$d22/run-20260101T000000"
echo mine >"$d22/loop-check.md.tmp"
echo mine >"$d22/pr.json.bak"
mkdir "$d22/pr.json.4242" "$d22/.pr.json.tmp.1"
gc --purge
check "names: exit 0" "$rc" 0
check "names: the run's files go, look-alikes and earlier versions' temporary files stay" "$(names "$d21")" \
	"loop-check.md.Ab3dE9 loop-check.md.backup pr.json.4242 pr.json.backup preview-20260101T000000-02 round-notes.md run-20260101T000000-1 "
check "names: a folder with a suffix run_dir_new never writes keeps what it holds" \
	"$(cat "$d21/run-20260101T000000-1/notes.md")" mine
check "names: and says so" "$(line 'h/o/r#21')" \
	"h/o/r#21: removed (closed): the state folder's runs and pr.json; kept the state folder $d21: it holds other files (loop-check.md.Ab3dE9, loop-check.md.backup, pr.json.4242, pr.json.backup, preview-20260101T000000-02, round-notes.md, run-20260101T000000-1)"
check "names: the wrong type or a near name stays" "$(names "$d22")" \
	".pr.json.tmp.1 loop-check.md loop-check.md.tmp pr.json.4242 pr.json.bak preview-x round-0 round-1 run-20260101T00000 run-20260101T000000 run-latest "
check "names: a folder named loop-check.md keeps what it holds" "$(cat "$d22/loop-check.md/sub/f")" mine
check "names: a symlink named round-1 stays, and so does where it leads" \
	"$(readlink "$d22/round-1") $(cat "$t/target/f")" "$t/target mine"
unset GH_PR_REVIEW_STATE

# A symbolic ref in the PR's ref folder, pointing at my branch: deleted itself (no dereference), the branch stays.
scenario s-symref
make_pr "$clone" o/r 23 feat/twentythree
pr_state o/r 23 MERGED
git -C "$clone" symbolic-ref refs/pr-review/h/o/r/23/extra refs/heads/mine
mine_sha=$(git -C "$clone" rev-parse refs/heads/mine)
gc
check "symref: exit 0" "$rc" 0
check "symref: my branch stays" "$(git -C "$clone" rev-parse --verify --quiet refs/heads/mine || echo gone)" "$mine_sha"
check "symref: the PR's refs, the symbolic one too, are gone" "$(refs_of "$clone" o/r 23)" ""
check "symref: the symbolic ref itself is gone" \
	"$(git -C "$clone" symbolic-ref -q refs/pr-review/h/o/r/23/extra || echo gone)" gone
unset GH_PR_REVIEW_STATE

# gc removes a review worktree only when it is clean: git status, with untracked, ignored and submodule changes, says
# nothing. Anything else in it may not be the tool's: another review's state folder (a --fresh run with
# GH_PR_REVIEW_STATE=./state from inside it, its lock held); a checkout of mine (a worktree of another repo, a file of
# mine changed in it); a file the repo ignores; a change to a file of the PR. Each is left, with what it holds and the
# command that removes it anyway, and so are the PR's refs and pr.json. The preview says the same, from the same state.
# Control: a file the PR tracks, named pid and holding a live PID, is no lock: removed.
scenario s-clean
make_pr "$clone" o/r 24 feat/twentyfour
wt24=$WORKTREE_DIR
pr_state o/r 24 CLOSED
inner="$wt24/state"
(
	export GH_PR_REVIEW_STATE="$inner"
	PR_STATE_DIR=$(pr_state_dir h x y 7)
	pr_state_mkdir
	lock_take "$PR_STATE_DIR/lock" "review of this PR"
	run=$(run_dir_new)
	echo review >"$run/review.md"
)
make_pr "$clone" o/r 27 feat/twentyseven
wt27=$WORKTREE_DIR
pr_state o/r 27 CLOSED
other="$t/other-repo"
git init -q -b main "$other"
echo theirs >"$other/g"
git -C "$other" add g
git -C "$other" commit -q -m g
git -C "$other" worktree add -q --detach "$wt27/dep"
echo "my work" >>"$wt27/dep/g"
make_pr "$clone" o/r 49 feat/fortynine
wt49=$WORKTREE_DIR
pr_state o/r 49 CLOSED
mkdir "$wt49/build"
echo mine >"$wt49/build/out"
make_pr "$clone" o/r 28 feat/twentyeight
wt28=$WORKTREE_DIR
pr_state o/r 28 CLOSED
echo mine >>"$wt28/f"
make_pr "$clone" o/r 48 feat/fortyeight
wt48=$WORKTREE_DIR
pr_state o/r 48 CLOSED
check "clean: the PR tracks a pid file with a live PID" "$(cat "$wt48/fixtures/pid")" "$$"
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "clean: the preview changes nothing" "$(everything)" "$before"
gc
check "clean: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "clean: exit 1" "$rc" 1
fix() { # <worktree>: the end of the line of a worktree that is left
	printf '; to remove it with them: git -C %q worktree remove --force %q' "$clone" "$1"
}
check "clean: another review's state folder: left, with what it holds" \
	"$(line 'h/o/r#24' | sed 's/run-[0-9T]*/run-X/')" \
	"h/o/r#24: failed (closed): the worktree $wt24 was left as it is: it is not clean (?? state/.gh-pr-review-state, ?? state/h/x/y/7/.gh-pr-review-pr, ?? state/h/x/y/7/lock/pid and 1 more)$(fix "$wt24")"
check "clean: the other state folder's history and lock stay" \
	"$(there "$inner/h/x/y/7/run-"*/review.md) $(cat "$inner/h/x/y/7/lock/pid")" "there $$"
check "clean: that worktree, its refs and pr.json stay" \
	"$(registered "$clone" "$wt24") $(refs_of "$clone" o/r 24) $(there "$states/h/o/r/24/pr.json")" \
	"registered base head round-1 round-1-base  there"
check "clean: a worktree of another repo in it: left" "$(line 'h/o/r#27')" \
	"h/o/r#27: failed (closed): the worktree $wt27 was left as it is: it is not clean (?? dep/)$(fix "$wt27")"
check "clean: that worktree's change and its registration stay" \
	"$(cat "$wt27/dep/g" | paste -sd ' ' -) $(registered "$other" "$wt27/dep") $(refs_of "$clone" o/r 27)" \
	"theirs my work registered base head round-1 round-1-base "
check "clean: an ignored file: left" "$(line 'h/o/r#49')" \
	"h/o/r#49: failed (closed): the worktree $wt49 was left as it is: it is not clean (!! build/out)$(fix "$wt49")"
check "clean: the ignored file stays" "$(cat "$wt49/build/out") $(registered "$clone" "$wt49")" "mine registered"
check "clean: a file of the PR changed: left" "$(line 'h/o/r#28')" \
	"h/o/r#28: failed (closed): the worktree $wt28 was left as it is: it is not clean ( M f)$(fix "$wt28")"
check "clean: the change stays" "$(tail -1 "$wt28/f")" mine
check "clean: control: a tracked pid file is no lock: removed" "$(line 'h/o/r#48')" \
	"h/o/r#48: removed (closed): the worktree $wt48, 4 refs"
git -C "$clone" worktree remove --force "$wt28" 2>/dev/null || true
gc
check "clean: removed by hand, a later gc finishes: its refs" "$(line 'h/o/r#28')" "h/o/r#28: removed (closed): 4 refs"
unset GH_PR_REVIEW_STATE

# --purge and a PR folder without pr.json (--fresh runs): taken as the tool's only with a run folder in it (or its
# marker, below); its path is checked (no symlink) before its lock is taken. GH_PR_REVIEW_STATE=. can hold folders that
# only look like PR folders.
scenario s-nopr
mkdir -p "$states/h/x/y/7" "$states/h/x/y/8/notes" "$states/h/x/y/9/run-20260101T000000" "$t/linked/7/run-20260101T000000"
ln -s "$t/linked" "$states/h/x/z"
chmod 500 "$t/linked/7"
for n in 7 8 9; do pr_state x/y "$n" CLOSED; done
pr_state x/z 7 CLOSED
gc --purge
chmod 700 "$t/linked/7"
check "no pr.json: exit 1 (the symlink)" "$rc" 1
check "no pr.json, no run folder: no line" "$(line 'h/x/y#7')$(line 'h/x/y#8')" ""
check "no pr.json, no run folder: not asked to GitHub" "$(grep -c 'pr view [78] --repo h/x/y' "$t/gh.log")" 0
check "no pr.json, no run folder: left as it is" "$(there "$states/h/x/y/7") $(names "$states/h/x/y/8")" "there notes "
check "no pr.json, a run folder: removed" "$(line 'h/x/y#9')" "h/x/y#9: removed (closed): the state folder $states/h/x/y/9"
check "no pr.json, behind a symlink: left, before its lock" "$(line 'h/x/z#7')" \
	"h/x/z#7: failed (closed): the state folder was left as it is: $states/h/x/z is a symlink, or not a folder"
check "no pr.json, behind a symlink: kept" "$(names "$t/linked/7")" "run-20260101T000000 "
# The state folder's marker is no evidence that a folder in it is the tool's: with GH_PR_REVIEW_STATE=., one review
# marks a folder that holds yours. --purge takes a PR folder as the tool's only by what is in it: its marker
# .gh-pr-review-pr, pr.json, or a run folder. A folder of mine beside a real PR, and one that holds only a loop-check.md
# (a run made before the markers can leave that), are left, and gh is not asked about them.
scenario s-nopr-marked
echo "gh-pr-review state folder" >"$states/.gh-pr-review-state"
fresh_pr o/r 61 CLOSED
mkdir -p "$states/h/x/y/7" "$states/h/x/y/8" "$states/h/x/y/9"
echo mine >"$states/h/x/y/8/loop-check.md"
echo h/x/y/9 >"$states/h/x/y/9/.gh-pr-review-pr"
for n in 7 8 9; do pr_state x/y "$n" CLOSED; done
gc --purge
check "marked: exit 0" "$rc" 0
check "marked: a folder of mine beside a PR: no line, gh not asked, left" \
	"$(line 'h/x/y#7')|$(grep -c 'pr view 7 --repo h/x/y' "$t/gh.log")|$(there "$states/h/x/y/7")" "|0|there"
check "marked: a folder with only a loop-check.md: no line, gh not asked, left" \
	"$(line 'h/x/y#8')|$(grep -c 'pr view 8 --repo h/x/y' "$t/gh.log")|$(cat "$states/h/x/y/8/loop-check.md")" "|0|mine"
check "marked: a folder with the PR's marker: removed" "$(line 'h/x/y#9')" \
	"h/x/y#9: removed (closed): the state folder $states/h/x/y/9"
check "marked: the real PR: removed" "$(line 'h/o/r#61') $(there "$states/h/o")" \
	"h/o/r#61: removed (closed): the state folder $states/h/o/r/61 gone"
unset GH_PR_REVIEW_STATE

# --purge deletes run folders with all they hold: before it deletes anything in a PR's folder, it checks every run
# folder it would delete. A --fresh run's checkout, <run>/repo, must be clean, as a review worktree; nothing in a run
# folder may be another checkout (a .git) or another state folder (a marker, pr.json, loop-check.md, lock). Else nothing
# in the PR's folder is deleted, pr.json included, and the line names what is there. The preview says the same.
# 51: another PR's state folder in the archived checkout (GH_PR_REVIEW_STATE=./state from <run>/repo), its lock held.
# 52: a worktree of another repo in the checkout, a change of mine in it. 54: a state folder made before the markers in
# a run folder, beside the checkout. 53, control: a clean checkout and a run's files: all go.
scenario s-fresh
fresh_run() { # <N> <run>: a closed PR reviewed with --fresh, its checkout in <run>/repo
	fresh_pr o/r "$1" CLOSED
	mkdir -p "$states/h/o/r/$1/$2/context"
	echo body >"$states/h/o/r/$1/$2/context/pr-body.md"
	echo review >"$states/h/o/r/$1/$2/review.md"
	git clone -q https://h/o/r.git "$states/h/o/r/$1/$2/repo"
}
fresh_run 51 preview-20260101T000000
repo51="$states/h/o/r/51/preview-20260101T000000/repo"
(
	cd "$repo51"
	GH_PR_REVIEW_STATE=./state
	state_root_pin
	PR_STATE_DIR=$(pr_state_dir h x y 5)
	pr_state_mkdir
	lock_take "$PR_STATE_DIR/lock" "review of this PR"
	run=$(run_dir_new)
	echo review >"$run/review.md"
)
mkdir "$states/h/o/r/51/round-1"
fresh_run 52 round-1
repo52="$states/h/o/r/52/round-1/repo"
git -C "$other" worktree add -q --detach "$repo52/dep"
echo "my work" >>"$repo52/dep/g"
fresh_run 54 round-2
mkdir -p "$states/h/o/r/54/round-2/old/h/x/y/8"
echo '{}' >"$states/h/o/r/54/round-2/old/h/x/y/8/pr.json"
fresh_run 53 round-1
before=$(everything)
gc --dry-run --purge
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "fresh: the preview changes nothing" "$(everything)" "$before"
gc --purge
check "fresh: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "fresh: exit 1" "$rc" 1
check "fresh: another PR's state folder in the checkout: nothing removed, named" \
	"$(line 'h/o/r#51')" \
	"h/o/r#51: failed (closed): the state folder was left as it is: its --fresh checkout $repo51 is not clean (?? state/.gh-pr-review-state, ?? state/h/x/y/5/.gh-pr-review-pr, ?? state/h/x/y/5/lock/pid and 1 more)"
check "fresh: that state folder's history and live lock stay" \
	"$(there "$repo51/state/h/x/y/5/run-"*/review.md) $(cat "$repo51/state/h/x/y/5/lock/pid")" "there $$"
check "fresh: the PR's folder stays whole, pr.json too" "$(names "$states/h/o/r/51")" \
	"pr.json preview-20260101T000000 round-1 "
check "fresh: a worktree of another repo in the checkout: nothing removed, named" "$(line 'h/o/r#52')" \
	"h/o/r#52: failed (closed): the state folder was left as it is: its --fresh checkout $repo52 is not clean (?? dep/)"
check "fresh: that worktree's change and its registration stay" \
	"$(paste -sd ' ' - <"$repo52/dep/g") $(registered "$other" "$repo52/dep") $(there "$states/h/o/r/52/pr.json")" \
	"theirs my work registered there"
check "fresh: a state folder in a run folder: nothing removed, named" "$(line 'h/o/r#54')" \
	"h/o/r#54: failed (closed): the state folder was left as it is: $states/h/o/r/54/round-2/old/h/x/y/8/pr.json is not what a run writes there"
check "fresh: it stays" "$(there "$states/h/o/r/54/round-2/old/h/x/y/8/pr.json") $(there "$states/h/o/r/54/pr.json")" \
	"there there"
check "fresh: control: a clean checkout: all removed" "$(line 'h/o/r#53') $(there "$states/h/o/r/53")" \
	"h/o/r#53: removed (closed): the state folder $states/h/o/r/53 gone"
unset GH_PR_REVIEW_STATE

# A worktree whose folder is gone: its registration is removed only when its recorded path is still where the run puts
# it, and the folders on the way pass the checks; else it is left, and pr.json too (no --purge).
scenario s-missing
make_pr "$clone" o/r 25 feat/twentyfive
wt25=$WORKTREE_DIR
pr_state o/r 25 CLOSED
mv "$(dirname "$wt25")" "$t/moved25"
rm -rf "$t/moved25/25"
ln -s "$t/moved25" "$(dirname "$wt25")"
make_pr "$clone" o/r 29 feat/twentynine
wt29=$WORKTREE_DIR
pr_state o/r 29 CLOSED
rm -rf "$wt29"
echo "gitdir: /nowhere" >"$(dirname "$wt29")/.git"
gc --purge
check "missing: exit 1" "$rc" 1
check "missing, a symlink on the way: left, with why" "$(line 'h/o/r#25')" \
	"h/o/r#25: failed (closed): the worktree $wt25 was left as it is: it leads to $t/moved25/25 now (a symlink on the way), and $clone still lists it"
check "missing, a symlink on the way: still registered, pr.json kept" \
	"$(registered "$clone" "$wt25") $(there "$states/h/o/r/25/pr.json")" "registered there"
check "missing, a .git on the way: left, with why" "$(line 'h/o/r#29')" \
	"h/o/r#29: failed (closed): the worktree $wt29 was left as it is: $wt29 is inside $clone.reviews/h/o/r/feat-twentynine, which has a .git, a checkout's even when git cannot read it. Nothing was made or changed there."
check "missing, a .git on the way: still registered, pr.json kept" \
	"$(registered "$clone" "$wt29") $(there "$states/h/o/r/29/pr.json")" "registered there"
rm "$(dirname "$wt25")" "$(dirname "$wt29")/.git"
gc --purge
check "missing, resolved: exit 0" "$rc" 0
check "missing, resolved: the registrations removed" "$(line 'h/o/r#25')|$(line 'h/o/r#29')" \
	"h/o/r#25: removed (closed): the worktree $wt25 (its folder was already gone), 4 refs, the state folder $states/h/o/r/25|h/o/r#29: removed (closed): the worktree $wt29 (its folder was already gone), 4 refs, the state folder $states/h/o/r/29"
unset GH_PR_REVIEW_STATE

# A removal that fails is a failure (exit 1), named: a run folder rm can't delete (pr.json, deleted last, stays for a
# retry), a folder emptied that rmdir can't remove (in the state folder, in .reviews). A folder that holds files is not.
scenario s-rmdir
fresh_pr o/r 31 CLOSED
d31="$states/h/o/r/31"
mkdir -p "$d31/round-1/sub"
echo review >"$d31/round-1/sub/review.md"
echo loop >"$d31/loop-check.md"
chmod 500 "$d31/round-1/sub"
make_pr "$clone" o/r 30 feat/thirty
wt30=$WORKTREE_DIR
pr_state o/r 30 CLOSED
fresh_pr o/q 32 CLOSED
chmod 500 "$clone.reviews/h/o/r" "$states/h/o/q"
gc --purge
chmod 700 "$d31/round-1/sub" "$clone.reviews/h/o/r" "$states/h/o/q"
check "rmdir: exit 1" "$rc" 1
check "rmdir: a run folder rm can't delete: failed, named" "$(line 'h/o/r#31')" \
	"h/o/r#31: failed (closed): could not remove $d31/round-1, so the rest of the state folder was left"
check "rmdir: pr.json stays for a retry" "$(there "$d31/pr.json")" there
check "rmdir: the PR's folder, in a folder that can't be changed: failed first, named, pr.json kept" \
	"$(line 'h/o/q#32') $(there "$states/h/o/q/32/pr.json")" \
	"h/o/q#32: failed (closed): the state folder was left as it is: $states/h/o/q can't be changed, so it can't be removed from there there"
check "rmdir: an emptied folder in .reviews rmdir can't remove: failed, named" "$(line 'h/o/r#30')" \
	"h/o/r#30: failed (closed): could not remove the folder $clone.reviews/h/o/r/feat-thirty: Permission denied; removed the worktree $wt30, 4 refs"
scenario s-rmdir-root
fresh_pr o/r 33 CLOSED
chmod 500 "$states"
gc --purge
chmod 700 "$states"
check "rmdir: an emptied folder in the state folder rmdir can't remove: exit 1" "$rc" 1
check "rmdir: an emptied folder in the state folder rmdir can't remove: failed, named" "$(line 'h/o/r#33')" \
	"h/o/r#33: failed (closed): could not remove the folder $states/h: Permission denied; removed the state folder $states/h/o/r/33"
unset GH_PR_REVIEW_STATE

# --dry-run --purge and --purge on the same state: the preview says what the run then does (its lines, its total, its
# exit code), what stays and what a retry needs. A file of mine; a lock folder that is not a lock (a file of mine in it,
# or a dead run's with one); a clean folder; a folder in one that can't be changed; a dead run's lock with an empty
# lock.takeover (taken over); a clone lock that is not a lock.
scenario s-paired
fresh_pr o/r 41 CLOSED
mkdir "$states/h/o/r/41/round-1"
echo mine >"$states/h/o/r/41/notes.txt"
fresh_pr o/r 42 CLOSED
mkdir "$states/h/o/r/42/lock"
echo mine >"$states/h/o/r/42/lock/notes"
fresh_pr o/r 43 CLOSED
mkdir "$states/h/o/r/43/round-1" "$states/h/o/r/43/preview-20260101T000000"
fresh_pr o/q 44 CLOSED
mkdir "$states/h/o/q/44/round-1"
sh -c 'exit 0' &
dead=$!
wait "$dead" || true
fresh_pr o/r 45 CLOSED
mkdir "$states/h/o/r/45/lock"
echo "$dead" >"$states/h/o/r/45/lock/pid"
echo mine >"$states/h/o/r/45/lock/notes"
fresh_pr o/r 46 CLOSED
mkdir "$states/h/o/r/46/lock" "$states/h/o/r/46/lock.takeover" "$states/h/o/r/46/round-2"
echo "$dead" >"$states/h/o/r/46/lock/pid"
make_pr "$clone" o/r 47 feat/fortyseven
wt47=$WORKTREE_DIR
pr_state o/r 47 CLOSED
mkdir -p "$clone.reviews/.locks/h/o/r/47"
echo mine >"$clone.reviews/.locks/h/o/r/47/notes"
# 55: an empty PR lock that can't be changed (mode 0500): its pid file can't be made. 56: a clone without a clone lock
# yet, whose .reviews, the nearest folder there on the lock's path, can't be changed.
fresh_pr o/r 55 CLOSED
mkdir -m 500 "$states/h/o/r/55/lock"
clone3="$t/repos/p"
git clone -q https://h/o/r.git "$clone3"
make_pr "$clone3" o/r 56 feat/fiftysix
wt56=$WORKTREE_DIR
pr_state o/r 56 CLOSED
chmod 500 "$clone3.reviews"
chmod 500 "$states/h/o/q"
before=$(cd "$states" && find . | LC_ALL=C sort)
gc --dry-run --purge
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' \
	-e 's/would keep/kept/' "$t/out")
check "paired: the preview changes nothing" "$(cd "$states" && find . | LC_ALL=C sort)" "$before"
gc --purge
chmod 700 "$states/h/o/q" "$states/h/o/r/55/lock" "$clone3.reviews"
check "paired: the preview's exit code is the run's" "$dry_rc" "$rc"
check "paired: the preview's lines are the run's" "$preview" "$(cat "$t/out")"
check "paired: exit 1" "$rc" 1
check "paired: a file of mine stays, alone" "$(names "$states/h/o/r/41")" "notes.txt "
check "paired: a lock folder with a file of mine: all stays" "$(names "$states/h/o/r/42") $(names "$states/h/o/r/42/lock")" \
	"lock pr.json  notes "
check "paired: a clean folder is gone" "$(there "$states/h/o/r/43")" gone
check "paired: in a folder that can't be changed: all stays" "$(names "$states/h/o/q/44")" "pr.json round-1 "
check "paired: a dead run's lock with a file of mine: the rest stays" "$(names "$states/h/o/r/45") $(names "$states/h/o/r/45/lock")" \
	"lock pr.json  notes "
check "paired: a dead run's lock and an empty lock.takeover: taken over, all gone" "$(there "$states/h/o/r/46")" gone
check "paired: a clone lock that is not a lock: the worktree, refs and pr.json stay" \
	"$(there "$wt47/f") $(refs_of "$clone" o/r 47) $(there "$states/h/o/r/47/pr.json")" \
	"there base head round-1 round-1-base  there"
check "paired: the lines" "$(cat "$t/out")" "h/o/q#44: failed (closed): the state folder was left as it is: $states/h/o/q can't be changed, so it can't be removed from there
h/o/r#41: removed (closed): the state folder's runs and pr.json; kept the state folder $states/h/o/r/41: it holds other files (notes.txt)
h/o/r#42: failed (closed): could not take its lock: not a lock folder (it has no pid file, and holds other files); it was left as it is: $states/h/o/r/42/lock
h/o/r#43: removed (closed): the state folder $states/h/o/r/43
h/o/r#45: failed (closed): could not take its lock: not a lock folder (it holds other files than the pid file of a run that is gone): that pid file was removed, and the other files were left as they are: $states/h/o/r/45/lock
h/o/r#46: removed (closed): the state folder $states/h/o/r/46
h/o/r#47: failed (closed): nothing was removed: not a lock folder (it has no pid file, and holds other files); it was left as it is: $clone.reviews/.locks/h/o/r/47
h/o/r#55: failed (closed): could not take its lock: could not take the lock: $states/h/o/r/55/lock
h/o/r#56: failed (closed): nothing was removed: could not take the lock, as $clone3.reviews can't be changed: $clone3.reviews/.locks/h/o/r/56
9 PRs: 3 removed, 0 kept, 0 skipped, 6 failed."
check "paired: an empty lock that can't be changed: all stays" "$(names "$states/h/o/r/55") [$(names "$states/h/o/r/55/lock")]" \
	"lock pr.json  []"
check "paired: a clone lock that can't be made: the worktree, refs and pr.json stay, no lock made" \
	"$(there "$wt56/f") $(refs_of "$clone3" o/r 56) $(there "$states/h/o/r/56/pr.json") $(there "$clone3.reviews/.locks")" \
	"there base head round-1 round-1-base  there gone"
unset GH_PR_REVIEW_STATE

# The folders left empty are removed on both paths, independently: a folder above the worktree that still holds another
# PR's worktree ends that walk only, and the closed PR's emptied .locks folders still go.
scenario s-tidy
clone4="$t/repos/g"
git clone -q https://h/o/r.git "$clone4"
make_pr "$clone4" o/r 57 feat/fiftyseven
wt57=$WORKTREE_DIR
pr_state o/r 57 CLOSED
make_pr "$clone4" o/r 58 feat/fiftyeight
pr_state o/r 58 OPEN
gc
check "tidy: exit 0" "$rc" 0
check "tidy: the closed PR removed" "$(line 'h/o/r#57')" "h/o/r#57: removed (closed): the worktree $wt57, 4 refs"
check "tidy: the open PR's folders stay, the closed PR's branch folder and the emptied .locks go" \
	"$(names "$clone4.reviews") $(names "$clone4.reviews/h/o/r") $(there "$(dirname "$wt57")")" "h  feat-fiftyeight  gone"
unset GH_PR_REVIEW_STATE

# A folder that can't be listed while looking for PRs is not an empty one: its line names it, the readable folders
# beside it are cleaned up, and gc exits 1, even when it found no PR. A state folder that is not there holds no PR (exit
# 0); one that can't be listed, or that can't be told to be there or not, is a failure.
scenario s-unlisted
fresh_pr o/r 7 CLOSED
fresh_pr o/s 8 CLOSED
chmod 300 "$states/h/o/r"
gc --dry-run
chmod 700 "$states/h/o/r"
check "unlisted: exit 1" "$rc" 1
check "unlisted: named, and the folder beside it cleaned up" "$(cat "$t/out")" \
	"$states/h/o/r: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were not looked at
h/o/s#8: would remove (closed): nothing to remove
Dry run, nothing was changed. 1 PR: 1 would be removed, 0 kept, 0 skipped, 0 failed; 1 folder could not be listed."
fresh_pr o/s 8 OPEN
chmod 300 "$states/h/o/r" "$states/h/o/s/8"
gc
chmod 700 "$states/h/o/r" "$states/h/o/s/8"
check "unlisted, and no PR found: exit 1" "$rc" 1
check "unlisted, and no PR found: named" "$(cat "$t/out")" \
	"$states/h/o/r: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were not looked at
$states/h/o/s/8: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were not looked at
No PRs found in $states, but 2 folders could not be listed."
chmod 300 "$states"
gc
chmod 700 "$states"
check "unlisted: a state folder that can't be listed: exit 1, named" "$rc $(head -1 "$t/out")" \
	"1 $states: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were not looked at"
mkdir -m 600 "$t/sealed"
GH_PR_REVIEW_STATE="$t/sealed/state" gc
chmod 700 "$t/sealed"
check "unlisted: a state folder that can't be told to be there: exit 1, named" "$rc $(head -1 "$t/out")" \
	"1 $t/sealed/state: failed: it could not be listed (it is not a folder that can be read and searched), so the PRs in it were not looked at"
GH_PR_REVIEW_STATE="$t/never-made" gc
check "unlisted: control: a state folder that is not there: exit 0" "$rc $(cat "$t/out")" "0 No PRs in $t/never-made."
unset GH_PR_REVIEW_STATE
exit "$fail"
