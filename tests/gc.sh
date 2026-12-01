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
unset GH_PR_REVIEW_STATE GH_USER GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_PR_REVIEW_USER \
	DELTA_REMOTE
mkdir -p "$HOME" "$t/bin" "$t/gh"
fail=0
states="$XDG_STATE_HOME/gh-pr-review"

check() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

# gh: `auth token --hostname <host> --user <login>` knows alice, bob and carol, logins of github.com and of h (the
# token token-<login>), and alice on ghe.example.com (token-alice-ghe). `pr view <N> --repo <host>/<owner>/<repo>
# --json state …` prints the state in $t/gh/<owner>_<repo>_<N>, and fails when there is none. Each call is logged with
# the token gh reads for the host it goes to (that of --repo, else github.com): GH_TOKEN for github.com,
# GH_ENTERPRISE_TOKEN for another host ("-": none).
cat >"$t/bin/gh" <<S
#!/usr/bin/env bash
h=github.com prev=""
for a in "\$@"; do
	[[ "\$prev" != --repo ]] || h=\${a%%/*}
	prev=\$a
done
if [[ "\$h" == github.com ]]; then tok=\${GH_TOKEN:--}; else tok=\${GH_ENTERPRISE_TOKEN:--}; fi
echo "\$tok|\$*" >>"$t/gh.log"
case "\$*" in
"auth token --hostname "*" --user "*)
	case "\$4 \${*: -1}" in
	"github.com alice" | "github.com bob" | "github.com carol" | "h alice" | "h bob" | "h carol") echo "token-\${*: -1}" ;;
	"ghe.example.com alice") echo token-alice-ghe ;;
	# dave: a config gh can't read, as gh says it.
	*" dave") echo "failed to read configuration: invalid config file hosts.yml: invalid yaml" >&2; exit 1 ;;
	*) echo "no oauth token found for \$4 account \${*: -1}" >&2; exit 1 ;;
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
for n in 1 2 4 5 6 9 11 12 14 23 24 25 26 27 28 29 30 47 56 57 58 70 74 75 76 77 78 79 80 83 84 85 86 87 88 89 90 91 92 93 94 95; do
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
# 59 to 68 and 71: a head that tracks vendor/g, as the other repo below has it (theirs), and vendor/linked, a symlink to a
# folder elsewhere that holds a .git: gc's search for a .git must not follow it.
git -C "$seed" checkout -q -b b59 main
mkdir -p "$seed/vendor" "$t/elsewhere-git/.git"
echo theirs >"$seed/vendor/g"
ln -s "$t/elsewhere-git" "$seed/vendor/linked"
git -C "$seed" add vendor/g vendor/linked
git -C "$seed" commit -q -m "pr 59"
for n in 59 60 61 62 63 64 65 66 67 68 71; do
	git -C "$seed" push -q "$t/remote.git" "b59:refs/pull/$n/head"
done
# 72 and 73: a head with a submodule, deps/sdk, that a checkout leaves as an empty folder (it is not initialized).
git -C "$seed" checkout -q -b b72 main
printf '[submodule "sdk"]\n\tpath = deps/sdk\n\turl = https://h/o/sdk.git\n' >"$seed/.gitmodules"
git -C "$seed" add .gitmodules
git -C "$seed" update-index --add --cacheinfo "160000,$(git -C "$seed" rev-parse main),deps/sdk"
git -C "$seed" commit -q -m "pr 72"
git -C "$seed" push -q "$t/remote.git" b72:refs/pull/72/head b72:refs/pull/73/head b72:refs/pull/81/head
# 82: a head with a submodule whose path is a newline, not initialized either.
git -C "$seed" checkout -q -b b82 main
git -C "$seed" update-index --add --cacheinfo "160000,$(git -C "$seed" rev-parse main),"$'\n'
git -C "$seed" commit -q -m "pr 82"
git -C "$seed" push -q "$t/remote.git" b82:refs/pull/82/head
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
	local list
	# The whole list first: grep -q stops at the first match, and git, still writing, would die of SIGPIPE, which
	# pipefail turns into "none".
	list=$(git -C "$1" worktree list --porcelain)
	if grep -qxF "worktree $2" <<<"$list"; then echo registered; else echo none; fi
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
# h/x/y/7: closed, a --fresh run only, no pr.json; h/x/y/8: closed, its pr.json a folder: passed over, gh not asked.
mkdir -p "$states/h/x/y/7/run-20260101T000000" "$states/h/x/y/8/pr.json"
pr_state x/y 7 CLOSED
pr_state x/y 8 CLOSED
echo '{}' >"$states/clones.json"

check "fixture: worktree 1 is there" "$(there "$wt1")" there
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
	"Dry run, nothing was changed. 12 PRs: 5 would be removed, 1 kept, 3 skipped, 3 failed."
check "dry-run: pr.json's account for 1" "$(grep -c '^token-alice|pr view 1 --repo h/o/r --json state' "$t/gh.log")" 1
check "dry-run: GH_PR_REVIEW_USER without one in pr.json" \
	"$(grep -c '^token-carol|pr view 2 --repo h/o/r' "$t/gh.log")" 1
check "dry-run: no line for a PR folder without pr.json, or whose pr.json is not a file, and gh not asked" \
	"$(line 'h/x/y#7')|$(line 'h/x/y#8')|$(grep -c 'pr view [78] --repo h/x/y' "$t/gh.log")" "||0"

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
check "merged: its state folder, its history, stays" \
	"$(there "$states/h/o/r/1/pr.json") $(cat "$states/h/o/r/1/round-1/review.md")" "there review"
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
check "gc: the total" "$(tail -1 "$t/out")" "12 PRs: 5 removed, 1 kept, 3 skipped, 3 failed."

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

# ── usage ──
gc --nope
check "an unknown option: exit 1" "$rc" 1
gc -h
check "-h: usage" "$(head -1 "$t/out")" "Usage: gh pr-review gc [--dry-run] [-u <login>]"
gc --purge
check "--purge is no option: exit 1, nothing done" "$rc $(head -1 "$t/err") $(there "$states/h/o/r/3/pr.json")" \
	"1 Unknown option for gc: --purge there"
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
	"h/o/r#24: failed (closed): the worktree $wt24 was left as it is: it is not clean (?? state/h/x/y/7/lock/pid, ?? state/h/x/y/7/run-X/review.md)$(fix "$wt24")"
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

# A worktree whose folder is gone: its registration is removed only when its recorded path is still where the run puts
# it, and the folders on the way pass the checks; else it is left, and its refs and pr.json too.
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
gc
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
gc
check "missing, resolved: exit 0" "$rc" 0
check "missing, resolved: the registrations removed" "$(line 'h/o/r#25')|$(line 'h/o/r#29')" \
	"h/o/r#25: removed (closed): the worktree $wt25 (its folder was already gone), 4 refs|h/o/r#29: removed (closed): the worktree $wt29 (its folder was already gone), 4 refs"
unset GH_PR_REVIEW_STATE

# A removal that fails is a failure (exit 1), named: a folder emptied in .reviews that rmdir can't remove. A folder that
# holds files is not.
scenario s-rmdir
make_pr "$clone" o/r 30 feat/thirty
wt30=$WORKTREE_DIR
pr_state o/r 30 CLOSED
chmod 500 "$clone.reviews/h/o/r"
gc
chmod 700 "$clone.reviews/h/o/r"
check "rmdir: exit 1" "$rc" 1
check "rmdir: an emptied folder in .reviews rmdir can't remove: failed, named" "$(line 'h/o/r#30')" \
	"h/o/r#30: failed (closed): could not remove the folder $clone.reviews/h/o/r/feat-thirty: Permission denied; removed the worktree $wt30, 4 refs"
unset GH_PR_REVIEW_STATE

# What git status can't see, and gc must: a checkout over files the PR tracks. Its .git is the only entry it adds, and
# git never lists a .git: in the tracked vendor/, a clone of mine with a commit no one else has (59), a worktree of
# another repo (60). Each is left, with the path and the command that removes it anyway, and its history or
# registration stays; so do the PR's refs and pr.json. On a case-insensitive file system (macOS's default), that clone's
# .git spelled .GIT (71): git finds it all the same, through the file system, and git status does not list it. A folder
# that find can't search, which git can't list either
# (61, vendor/ not readable: git warns), is left. Control (66): a worktree the run made, nothing added: removed. The
# preview says the same.
# Edits git status does not look at, each left with the file named, the edit kept: a file flagged assume-unchanged
# (62) or skip-worktree (63), a checkout made with core.ignoreStat=true, which flags every file assume-unchanged (68);
# an edit that keeps the file's size and mtime, with core.trustctime=false and core.checkStat=minimal in the clone's
# config (64). Control (67): an edit an fsmonitor hook of the clone's config does not report (rgit turns it off).
scenario s-hidden
for n in 59 60 61 62 63 64 66 67 71; do
	make_pr "$clone" o/r "$n" "feat/hidden-$n"
	pr_state o/r "$n" CLOSED
done
git -C "$clone" config core.ignoreStat true
make_pr "$clone" o/r 68 feat/hidden-68
git -C "$clone" config --unset core.ignoreStat
pr_state o/r 68 CLOSED
hidden_wt() { # <N>: the worktree the run made for PR <N>
	echo "$clone.reviews/h/o/r/feat-hidden-$1/$1"
}
wt59=$(hidden_wt 59) wt60=$(hidden_wt 60) wt61=$(hidden_wt 61) wt62=$(hidden_wt 62) wt63=$(hidden_wt 63)
wt64=$(hidden_wt 64) wt66=$(hidden_wt 66) wt67=$(hidden_wt 67) wt68=$(hidden_wt 68) wt71=$(hidden_wt 71)
git clone -q "$other" "$t/nested59"
git -C "$t/nested59" commit -q --allow-empty -m "mine, unpublished"
mv "$t/nested59/.git" "$wt59/vendor/.git"
rm -rf "$t/nested59"
touch "$t/CaseProbe"
if [[ -e "$t/caseprobe" ]]; then caseless=true; else caseless=false; fi
rm "$t/CaseProbe"
git clone -q "$other" "$t/nested71"
git -C "$t/nested71" commit -q --allow-empty -m "mine, unpublished, under .GIT"
nested71=$(git -C "$t/nested71" rev-parse HEAD)
mv "$t/nested71/.git" "$wt71/vendor/.GIT"
rm -rf "$t/nested71"
git -C "$other" worktree add -q --detach "$t/linked60"
mv "$t/linked60/.git" "$wt60/vendor/.git"
rm -rf "$t/linked60"
git -C "$wt60/vendor" worktree repair 2>/dev/null
chmod 300 "$wt61/vendor"
git -C "$wt62" update-index --assume-unchanged vendor/g
echo mine >>"$wt62/vendor/g"
git -C "$wt63" update-index --skip-worktree vendor/g
echo mine >>"$wt63/vendor/g"
echo mine >>"$wt68/f"
# 64: f's stat data in the index is an old mtime; then, a second later (a new ctime), f's 4 bytes are changed to 4
# others, and its mtime set back.
touch -t 200001010000 "$wt64/f"
git -C "$wt64" update-index -q --refresh
sleep 1
echo two >"$wt64/f"
touch -t 200001010000 "$wt64/f"
# 67: an fsmonitor hook that reports no change, its answer saved in the index, then an edit.
printf '#!/bin/sh\nexit 0\n' >"$t/fsmonitor-hook"
chmod +x "$t/fsmonitor-hook"
git -C "$clone" config core.fsmonitor "$t/fsmonitor-hook"
git -C "$clone" config core.fsmonitorHookVersion 1
git -C "$wt67" status --porcelain >/dev/null
echo mine >>"$wt67/f"
git -C "$clone" config core.trustctime false
git -C "$clone" config core.checkStat minimal
hidden_status() { # <worktree>: git status as gc reads it
	git -C "$1" status --porcelain --untracked-files=all --ignored --ignore-submodules=none 2>/dev/null
}
check "hidden: fixture: the run made the worktrees there, vendor/linked leading to a .git" \
	"$(there "$wt59/vendor/g") $(there "$wt66/vendor/linked/.git")" "there there"
check "hidden: fixture: git status sees nothing in 59 to 64, 67 and 68" \
	"$(for n in 59 60 61 62 63 64 67 68; do hidden_status "$(hidden_wt "$n")"; done)" ""
if [[ "$caseless" == true ]]; then
	check "hidden: fixture: 71's vendor/.GIT is the nested clone's .git, and git status does not list it" \
		"$(git -C "$wt71/vendor" rev-parse HEAD) [$(hidden_status "$wt71")]" "$nested71 []"
fi
check "hidden: fixture: 68's files are flagged assume-unchanged" "$(git -C "$wt68" ls-files -v | cut -c1 | sort -u)" h
check "hidden: fixture: 60's vendor/ is a worktree of the other repo" "$(registered "$other" "$wt60/vendor")" registered
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "hidden: the preview changes nothing" "$(everything)" "$before"
gc
chmod 700 "$wt61/vendor"
git -C "$clone" config --unset core.trustctime
git -C "$clone" config --unset core.checkStat
git -C "$clone" config --unset core.fsmonitor
git -C "$clone" config --unset core.fsmonitorHookVersion
check "hidden: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "hidden: exit 1" "$rc" 1
check "hidden: a clone of mine over tracked files: left, named" "$(line 'h/o/r#59')" \
	"h/o/r#59: failed (closed): the worktree $wt59 was left as it is: it holds another checkout's .git, which git status does not show (vendor/.git)$(fix "$wt59")"
check "hidden: that clone's unpublished commit stays" "$(git -C "$wt59/vendor" log -1 --format=%s 2>&1)" "mine, unpublished"
check "hidden: the worktree, its refs and pr.json stay" \
	"$(registered "$clone" "$wt59") $(refs_of "$clone" o/r 59) $(there "$states/h/o/r/59/pr.json")" \
	"registered base head round-1 round-1-base  there"
if [[ "$caseless" == true ]]; then
	check "hidden: a clone of mine over tracked files, its .git spelled .GIT: left, named" "$(line 'h/o/r#71')" \
		"h/o/r#71: failed (closed): the worktree $wt71 was left as it is: it holds another checkout's .git, which git status does not show (vendor/.git)$(fix "$wt71")"
	check "hidden: that clone's unpublished commit is still readable at its path, and the worktree, its refs and pr.json stay" \
		"$(git -C "$wt71/vendor" log -1 --format='%H %s' 2>&1) $(registered "$clone" "$wt71") $(refs_of "$clone" o/r 71) $(there "$states/h/o/r/71/pr.json")" \
		"$nested71 mine, unpublished, under .GIT registered base head round-1 round-1-base  there"
else
	echo "skip hidden: a nested clone's .git spelled .GIT: a case-insensitive file system's"
fi
check "hidden: a worktree of another repo over tracked files: left, named" "$(line 'h/o/r#60')" \
	"h/o/r#60: failed (closed): the worktree $wt60 was left as it is: it holds another checkout's .git, which git status does not show (vendor/.git)$(fix "$wt60")"
check "hidden: that worktree stays, registered" \
	"$(registered "$other" "$wt60/vendor") $(git -C "$wt60/vendor" rev-parse --is-inside-work-tree 2>&1)" "registered true"
check "hidden: control: a folder that can't be listed: left, git's warning named" "$(line 'h/o/r#61')" \
	"h/o/r#61: failed (closed): the worktree $wt61 was left as it is: it is not clean (warning: could not open directory 'vendor/': Permission denied)$(fix "$wt61")"
check "hidden: control: that folder's file and the worktree stay" "$(cat "$wt61/vendor/g") $(registered "$clone" "$wt61")" \
	"theirs registered"
check "hidden: an edited file flagged assume-unchanged: left, named" "$(line 'h/o/r#62')" \
	"h/o/r#62: failed (closed): the worktree $wt62 was left as it is: it has files that git status does not look at (assume-unchanged vendor/g)$(fix "$wt62")"
check "hidden: an edited file flagged skip-worktree: left, named" "$(line 'h/o/r#63')" \
	"h/o/r#63: failed (closed): the worktree $wt63 was left as it is: it has files that git status does not look at (skip-worktree vendor/g)$(fix "$wt63")"
check "hidden: a checkout made with core.ignoreStat=true: left, named" "$(line 'h/o/r#68')" \
	"h/o/r#68: failed (closed): the worktree $wt68 was left as it is: it has files that git status does not look at (assume-unchanged f, assume-unchanged vendor/g, assume-unchanged vendor/linked)$(fix "$wt68")"
check "hidden: the flagged edits stay, and the worktrees, refs and pr.json" \
	"$(tail -1 "$wt62/vendor/g") $(tail -1 "$wt63/vendor/g") $(tail -1 "$wt68/f") $(registered "$clone" "$wt62") $(registered "$clone" "$wt63") $(registered "$clone" "$wt68") $(refs_of "$clone" o/r 63) $(there "$states/h/o/r/68/pr.json")" \
	"mine mine mine registered registered registered base head round-1 round-1-base  there"
check "hidden: an edit that keeps the size and mtime, core.trustctime=false and core.checkStat=minimal: left" \
	"$(line 'h/o/r#64')" "h/o/r#64: failed (closed): the worktree $wt64 was left as it is: it is not clean ( M f)$(fix "$wt64")"
check "hidden: that edit stays" "$(cat "$wt64/f") $(registered "$clone" "$wt64")" "two registered"
check "hidden: control: an edit an fsmonitor hook does not report: left" "$(line 'h/o/r#67')" \
	"h/o/r#67: failed (closed): the worktree $wt67 was left as it is: it is not clean ( M f)$(fix "$wt67")"
check "hidden: control: that edit stays" "$(tail -1 "$wt67/f") $(registered "$clone" "$wt67")" "mine registered"
check "hidden: control: a worktree the run made: removed" "$(line 'h/o/r#66') $(there "$wt66")" \
	"h/o/r#66: removed (closed): the worktree $wt66, 4 refs gone"
unset GH_PR_REVIEW_STATE

# A submodule that is not initialized: its folder is empty, and git status does not look in it, nor does git worktree
# remove. A file of mine put in it (72), or only a file whose name is a newline (81), or a file in the folder of a
# submodule whose path is a newline (82), is left, named, and stays at its path; so do the worktree, its refs and
# pr.json. Control (73): its folder empty, as the run made it: removed. The preview says the same.
scenario s-gitlink
make_pr "$clone" o/r 72 feat/gitlink-72
wt72=$WORKTREE_DIR
pr_state o/r 72 CLOSED
make_pr "$clone" o/r 73 feat/gitlink-73
wt73=$WORKTREE_DIR
pr_state o/r 73 CLOSED
make_pr "$clone" o/r 81 feat/gitlink-81
wt81=$WORKTREE_DIR
pr_state o/r 81 CLOSED
make_pr "$clone" o/r 82 feat/gitlink-82
wt82=$WORKTREE_DIR
pr_state o/r 82 CLOSED
echo mine >"$wt72/deps/sdk/notes.txt"
echo mine >"$wt81/deps/sdk/"$'\n'
echo mine >"$wt82/"$'\n'"/notes.txt"
check "gitlink: fixture: the submodule's folder, empty in 73, and git status sees nothing in 72" \
	"$(git -C "$wt73" ls-files -s deps/sdk | cut -c1-6) [$(names "$wt73/deps/sdk")] [$(hidden_status "$wt72")]" \
	"160000 [] []"
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "gitlink: the preview changes nothing" "$(everything)" "$before"
gc
check "gitlink: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "gitlink: a file in the folder of a submodule that is not checked out: left, named" "$(line 'h/o/r#72')" \
	"h/o/r#72: failed (closed): the worktree $wt72 was left as it is: it holds files where a submodule is not checked out, which git status does not show (deps/sdk)$(fix "$wt72")"
check "gitlink: that file is still at its path, and the worktree, its refs and pr.json stay" \
	"$(cat "$wt72/deps/sdk/notes.txt") $(registered "$clone" "$wt72") $(refs_of "$clone" o/r 72) $(there "$states/h/o/r/72/pr.json")" \
	"mine registered base head round-1 round-1-base  there"
check "gitlink: a file named newline, alone in the folder of a submodule that is not checked out: left, named" \
	"$(line 'h/o/r#81')" \
	"h/o/r#81: failed (closed): the worktree $wt81 was left as it is: it holds files where a submodule is not checked out, which git status does not show (deps/sdk)$(fix "$wt81")"
check "gitlink: that file is still at its path, and the worktree, its refs and pr.json stay" \
	"$(cat "$wt81/deps/sdk/"$'\n') $(registered "$clone" "$wt81") $(refs_of "$clone" o/r 81) $(there "$states/h/o/r/81/pr.json")" \
	"mine registered base head round-1 round-1-base  there"
check "gitlink: a file in the folder of a submodule whose path is a newline: left, the path named" "$(line 'h/o/r#82')" \
	"h/o/r#82: failed (closed): the worktree $wt82 was left as it is: it holds files where a submodule is not checked out, which git status does not show ($'\\n')$(fix "$wt82")"
check "gitlink: that file is still at its path, and the worktree, its refs and pr.json stay" \
	"$(cat "$wt82/"$'\n'"/notes.txt") $(registered "$clone" "$wt82") $(refs_of "$clone" o/r 82) $(there "$states/h/o/r/82/pr.json")" \
	"mine registered base head round-1 round-1-base  there"
check "gitlink: control: the submodule's folder empty, as the run made it: removed" "$(line 'h/o/r#73') $(there "$wt73")" \
	"h/o/r#73: removed (closed): the worktree $wt73, 4 refs gone"
unset GH_PR_REVIEW_STATE

# Commits that only the review worktree names go with it: its HEAD, its HEAD's reflog, and its own refs
# (refs/worktree/*, refs/bisect/*, refs/rewritten/*). Each must be in a ref that stays, or be a PR head the run checked
# out there, else the worktree is left, its line names the commits, and they are still there, at the ref that names them; so are
# the PR's refs and pr.json. A commit on its detached HEAD (74, as a reviewer that commits past the wrapper leaves it), a
# commit then reset away (75, only in the reflog), a commit on refs/worktree/x (76); a rebase stopped mid-way (79).
# Controls: a commit that is on a branch of mine (77): removed, the branch keeps it. Worktrees the run moved across
# rounds (its own code): a head pushed on top, then force-pushed, each round pinned (78); two --no-post runs, the first
# making the worktree, each at a head that was then force-pushed away, so no ref has it, then a posted round (80):
# removed, as the run checked those heads out. The preview says the same.
scenario s-commits
for n in 74 75 76 77 78 79; do
	make_pr "$clone" o/r "$n" "feat/commits-$n"
	pr_state o/r "$n" CLOSED
done
commits_wt() { # <N>
	echo "$clone.reviews/h/o/r/feat-commits-$1/$1"
}
wt74=$(commits_wt 74) wt75=$(commits_wt 75) wt76=$(commits_wt 76) wt77=$(commits_wt 77) wt78=$(commits_wt 78)
wt79=$(commits_wt 79) wt80=$(commits_wt 80)
next_round() { # <N> <K or nothing>: a run on PR <N>'s head now, its round <K> pinned (posted), or none (--no-post)
	local key="h/o/r/$1" sha
	PR_STATE_DIR="$states/$key"
	fetch_pr "$clone" https://h/o/r.git "$key" main
	sha=$(git -C "$clone" rev-parse "$(pr_refs "$key")/head")
	review_worktree "$clone" "$key" "feat/commits-$1" "$sha" 2>/dev/null
	[[ -z "$2" ]] || mark_round "$clone" "$key" "$2" "$sha"
}
push_head() { # <N> <message> [--amend]: a new head for PR <N> on its branch in the seed, pushed with force
	git -C "$seed" checkout -q "b$1"
	echo "$2" >>"$seed/f"
	git -C "$seed" commit -q -a ${3:+"$3"} -m "$2"
	git -C "$seed" push -q -f "$t/remote.git" "b$1:refs/pull/$1/head"
}
git -C "$wt74" commit -q --allow-empty -m "mine, on the review worktree's HEAD"
c74=$(git -C "$wt74" rev-parse HEAD)
git -C "$wt75" commit -q --allow-empty -m "mine, reset away"
c75=$(git -C "$wt75" rev-parse HEAD)
git -C "$wt75" reset -q --hard HEAD~1
c76=$(git -C "$wt76" commit-tree -p HEAD -m "mine, on refs/worktree/x" "HEAD^{tree}")
git -C "$wt76" update-ref refs/worktree/x "$c76"
git -C "$wt77" commit -q --allow-empty -m "mine, on my branch"
c77=$(git -C "$wt77" rev-parse HEAD)
git -C "$wt77" branch -q mine77
push_head 78 "pr 78, on top"
next_round 78 2
push_head 78 "pr 78, force-pushed" --amend
next_round 78 3
pr_state o/r 80 CLOSED
next_round 80 ""
w80=$(git -C "$wt80" rev-parse HEAD)
push_head 80 "pr 80, previewed" --amend
next_round 80 ""
x80=$(git -C "$wt80" rev-parse HEAD)
push_head 80 "pr 80, force-pushed" --amend
next_round 80 2
GIT_SEQUENCE_EDITOR="sed -i.bak s/^pick/edit/" git -C "$wt79" rebase -q -i HEAD~1 2>/dev/null
check "commits: fixture: git status sees nothing in 74 to 80" \
	"$(for n in 74 75 76 77 78 79 80; do hidden_status "$(commits_wt "$n")"; done)" ""
check "commits: fixture: 75's commit only in its reflog, 76's only on refs/worktree/x" \
	"$(git -C "$wt75" rev-parse "HEAD@{1}") $(git -C "$wt76" rev-parse refs/worktree/x) $(git -C "$clone" for-each-ref --contains "$c75" --contains "$c76")" \
	"$c75 $c76 "
check "commits: fixture: 78's head moved by the run across three rounds, the last two force-pushed over" \
	"$(git -C "$wt78" reflog --format=%H HEAD | wc -l | tr -d ' ') $(git -C "$wt78" rev-parse HEAD) $(refs_of "$clone" o/r 78)" \
	"3 $(git -C "$clone" rev-parse refs/pr-review/h/o/r/78/round-3) base head round-1 round-1-base round-2 round-2-base round-3 round-3-base "
check "commits: fixture: 80's two previewed heads, in its reflog, are in no ref" \
	"$(git -C "$wt80" reflog --format=%H HEAD | grep -cx -e "$w80" -e "$x80") [$(git -C "$clone" for-each-ref --contains "$w80" --contains "$x80")]" \
	"2 []"
check "commits: fixture: 79's rebase stopped" "$(there "$(git -C "$wt79" rev-parse --absolute-git-dir)/rebase-merge")" there
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "commits: the preview changes nothing" "$(everything)" "$before"
gc
check "commits: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "commits: exit 1" "$rc" 1
named() { # <N> <commit>: the line of a worktree left for the commit it names
	printf 'h/o/r#%s: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' \
		"$1" "$(commits_wt "$1")" "$2" "$(fix "$(commits_wt "$1")")"
}
check "commits: a commit on its detached HEAD: left, its ID named" "$(line 'h/o/r#74')" "$(named 74 "$c74")"
check "commits: that commit is still its HEAD, readable by its ID; its refs and pr.json stay" \
	"$(git -C "$wt74" rev-parse HEAD) $(git -C "$clone" log -1 --format=%s "$c74") $(refs_of "$clone" o/r 74) $(there "$states/h/o/r/74/pr.json")" \
	"$c74 mine, on the review worktree's HEAD base head round-1 round-1-base  there"
check "commits: a commit reset away, only in the reflog: left, its ID named" "$(line 'h/o/r#75')" "$(named 75 "$c75")"
check "commits: that commit is still in its reflog, readable by its ID; its refs and pr.json stay" \
	"$(git -C "$wt75" rev-parse "HEAD@{1}") $(git -C "$clone" log -1 --format=%s "$c75") $(refs_of "$clone" o/r 75) $(there "$states/h/o/r/75/pr.json")" \
	"$c75 mine, reset away base head round-1 round-1-base  there"
check "commits: a commit on refs/worktree/x: left, its ID named" "$(line 'h/o/r#76')" "$(named 76 "$c76")"
check "commits: that commit is still on refs/worktree/x; its refs and pr.json stay" \
	"$(git -C "$wt76" rev-parse refs/worktree/x) $(refs_of "$clone" o/r 76) $(there "$states/h/o/r/76/pr.json")" \
	"$c76 base head round-1 round-1-base  there"
check "commits: a rebase stopped mid-way: left, named" "$(line 'h/o/r#79')" \
	"h/o/r#79: failed (closed): the worktree $wt79 was left as it is: an operation is in progress in it (rebase-merge)$(fix "$wt79")"
check "commits: that rebase is still in progress; its refs and pr.json stay" \
	"$(there "$(git -C "$wt79" rev-parse --absolute-git-dir)/rebase-merge") $(refs_of "$clone" o/r 79) $(there "$states/h/o/r/79/pr.json")" \
	"there base head round-1 round-1-base  there"
check "commits: control: a commit that is on a branch of mine: removed, the branch keeps it" \
	"$(line 'h/o/r#77') $(git -C "$clone" rev-parse mine77)" "h/o/r#77: removed (closed): the worktree $wt77, 4 refs $c77"
check "commits: control: three rounds of the run, force-pushed, each pinned: removed" \
	"$(line 'h/o/r#78') $(there "$wt78")" "h/o/r#78: removed (closed): the worktree $wt78, 8 refs gone"
check "commits: control: two --no-post runs' heads, force-pushed away, then a posted round: removed" \
	"$(line 'h/o/r#80') $(there "$wt80")" "h/o/r#80: removed (closed): the worktree $wt80, 4 refs gone"
unset GH_PR_REVIEW_STATE

# The run records in pr.json the commit it made the review worktree at (worktree_sha): that one, and the PR heads its
# reflog says the run checked out (REVIEW_REFLOG), are the run's; any other commit the worktree names must be in a ref
# that stays. A worktree of mine made at the saved path, from a temporary branch of mine, detached, the branch then
# deleted (92): its first reflog entry is as git worktree add writes it, but at a commit of mine; left, the commit
# named, still its HEAD, readable; its refs and pr.json stay. A worktree an earlier version made (93: pr.json without
# worktree_sha, reused without a label), whose heads were merged into main with a merge commit: removed. The worktrees
# the run made and moved across rounds (78, 80, above) are the controls. The preview says the same.
scenario s-created
for n in 92 93; do
	make_pr "$clone" o/r "$n" "feat/created-$n"
	pr_state o/r "$n" CLOSED
done
wt92="$clone.reviews/h/o/r/feat-created-92/92" wt93="$clone.reviews/h/o/r/feat-created-93/93"
check "created: fixture: pr.json has the commit the run made the worktree at, its HEAD" \
	"$(jq -r .worktree_sha "$states/h/o/r/92/pr.json")" "$(git -C "$wt92" rev-parse HEAD)"
git -C "$clone" worktree remove "$wt92"
c92=$(git -C "$clone" commit-tree -p refs/pr-review/h/o/r/92/head -m "mine, on a temporary branch" \
	"refs/pr-review/h/o/r/92/head^{tree}")
git -C "$clone" branch -q tmp92 "$c92"
git -C "$clone" worktree add -q --detach "$wt92" tmp92
git -C "$clone" branch -q -D tmp92
check "created: fixture: 92's first reflog entry is git worktree add's, at my commit" \
	"$(head -1 "$(git -C "$wt92" rev-parse --absolute-git-dir)/logs/HEAD" | cut -d' ' -f1-2)" \
	"$(printf '%040d' 0) $c92"
# 93 as an earlier version leaves it: no worktree_sha, and the next round's head checked out without a label.
PR_STATE_DIR="$states/h/o/r/93"
jq 'del(.worktree_sha)' "$PR_STATE_DIR/pr.json" >"$t/pr.json" && mv "$t/pr.json" "$PR_STATE_DIR/pr.json"
push_head 93 "pr 93, on top"
fetch_pr "$clone" https://h/o/r.git h/o/r/93 main
git -C "$wt93" checkout -q --detach refs/pr-review/h/o/r/93/head
git -C "$seed" checkout -q main
git -C "$seed" merge -q --no-ff -m "merge 93" b93
git -C "$seed" push -q "$t/remote.git" main
git -C "$clone" fetch -q origin
check "created: fixture: 93's heads are in origin/main, and pr.json has no worktree_sha" \
	"$(git -C "$wt93" reflog --format=%H HEAD | while read -r c; do git -C "$clone" merge-base --is-ancestor "$c" origin/main && echo in; done | paste -sd' ' -) $(jq -r '.worktree_sha // "none"' "$PR_STATE_DIR/pr.json")" \
	"in in none"
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "created: the preview changes nothing" "$(everything)" "$before"
gc
check "created: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "created: a worktree of mine at the saved path, made at a commit of mine: left, named" "$(line 'h/o/r#92')" \
	"$(printf 'h/o/r#92: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' "$wt92" "$c92" "$(fix "$wt92")")"
check "created: that commit is still its HEAD, readable by its ID; its refs and pr.json stay" \
	"$(git -C "$wt92" rev-parse HEAD) $(git -C "$clone" log -1 --format=%s "$c92") $(refs_of "$clone" o/r 92) $(there "$states/h/o/r/92/pr.json")" \
	"$c92 mine, on a temporary branch base head round-1 round-1-base  there"
check "created: an earlier version's worktree, its heads merged into main: removed" "$(line 'h/o/r#93') $(there "$wt93")" \
	"h/o/r#93: removed (closed): the worktree $wt93, 4 refs gone"
unset GH_PR_REVIEW_STATE

# The commits the review worktree alone names are kept only by what gc leaves: no ref that gc may delete, nor the
# private refs of any PR, this one's or another's (another gc may be deleting them now), nor another review worktree's
# HEAD (another gc may be removing it). A commit made on its detached HEAD, this PR's base ref moved to it (83); the
# same commit, on no branch, the detached HEAD of two review worktrees (84, 85); a commit that another PR's private
# ref alone has (86, kept by open PR 87's round-2); a worktree an earlier version made (94: pr.json without
# worktree_sha), at its PR head, which only its PR's refs have. Each is left, the commit named, still at its HEAD,
# readable by its ID, and reachable; so are the refs and pr.json. Control (88): a commit that a worktree of mine,
# outside .reviews, has as its detached HEAD: removed. The preview says the same.
scenario s-roots
for n in 83 84 85 86 87 88 94; do
	make_pr "$clone" o/r "$n" "feat/roots-$n"
	pr_state o/r "$n" CLOSED
done
pr_state o/r 87 OPEN
roots_wt() { # <N>
	echo "$clone.reviews/h/o/r/feat-roots-$1/$1"
}
wt83=$(roots_wt 83) wt84=$(roots_wt 84) wt85=$(roots_wt 85) wt86=$(roots_wt 86) wt88=$(roots_wt 88) wt94=$(roots_wt 94)
git -C "$wt83" commit -q --allow-empty -m "mine, on 83's HEAD and its base ref"
c83=$(git -C "$wt83" rev-parse HEAD)
git -C "$clone" update-ref refs/pr-review/h/o/r/83/base "$c83"
git -C "$wt84" commit -q --allow-empty -m "mine, on 84's and 85's HEAD"
c84=$(git -C "$wt84" rev-parse HEAD)
git -C "$wt85" checkout -q --detach "$c84"
git -C "$wt86" commit -q --allow-empty -m "mine, on 86's HEAD and 87's round-2"
c86=$(git -C "$wt86" rev-parse HEAD)
git -C "$clone" update-ref refs/pr-review/h/o/r/87/round-2 "$c86"
git -C "$wt88" commit -q --allow-empty -m "mine, on 88's HEAD and my worktree's"
c88=$(git -C "$wt88" rev-parse HEAD)
git -C "$clone" worktree add -q --detach "$t/repos/r-mine88" "$c88"
jq 'del(.worktree_sha)' "$states/h/o/r/94/pr.json" >"$t/pr.json" && mv "$t/pr.json" "$states/h/o/r/94/pr.json"
c94=$(git -C "$wt94" rev-parse HEAD)
check "roots: fixture: 84's commit is on no ref, 86's on 87's round-2 only, 94's on its PR's refs only" \
	"[$(git -C "$clone" for-each-ref --contains "$c84")] $(git -C "$clone" for-each-ref --format='%(refname)' --contains "$c86") $(git -C "$clone" for-each-ref --format='%(refname)' --contains "$c94" | grep -vc '^refs/pr-review/h/o/r/94/')" \
	"[] refs/pr-review/h/o/r/87/round-2 0"
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "roots: the preview changes nothing" "$(everything)" "$before"
gc
check "roots: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
roots_named() { # <N> <commit>: the line of a worktree left for the commit it names
	printf 'h/o/r#%s: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' \
		"$1" "$(roots_wt "$1")" "$2" "$(fix "$(roots_wt "$1")")"
}
reachable() { # <commit>: whether git takes it for reachable (fsck: from a ref or a worktree's HEAD)
	local out
	# Its whole output first (see registered).
	out=$(git -C "$clone" fsck --unreachable --no-reflogs --no-progress 2>/dev/null)
	if grep -q "$1" <<<"$out"; then
		echo unreachable
	else
		echo reachable
	fi
}
check "roots: a commit on its HEAD that this PR's base ref has: left, named" "$(line 'h/o/r#83')" "$(roots_named 83 "$c83")"
check "roots: that commit is still its HEAD, readable, reachable; its refs, the base ref at it, and pr.json stay" \
	"$(git -C "$wt83" rev-parse HEAD) $(git -C "$clone" log -1 --format=%s "$c83") $(reachable "$c83") $(refs_of "$clone" o/r 83) $(git -C "$clone" rev-parse refs/pr-review/h/o/r/83/base) $(there "$states/h/o/r/83/pr.json")" \
	"$c83 mine, on 83's HEAD and its base ref reachable base head round-1 round-1-base  $c83 there"
check "roots: the same commit on two review worktrees' HEADs: both left, named" \
	"$(line 'h/o/r#84')|$(line 'h/o/r#85')" "$(roots_named 84 "$c84")|$(roots_named 85 "$c84")"
check "roots: that commit is still both HEADs, readable, reachable; their refs and pr.json stay" \
	"$(git -C "$wt84" rev-parse HEAD) $(git -C "$wt85" rev-parse HEAD) $(git -C "$clone" log -1 --format=%s "$c84") $(reachable "$c84") $(refs_of "$clone" o/r 84)$(refs_of "$clone" o/r 85)$(there "$states/h/o/r/84/pr.json") $(there "$states/h/o/r/85/pr.json")" \
	"$c84 $c84 mine, on 84's and 85's HEAD reachable base head round-1 round-1-base base head round-1 round-1-base there there"
check "roots: a commit that another PR's private ref alone has: left, named" "$(line 'h/o/r#86')" "$(roots_named 86 "$c86")"
check "roots: that commit is still its HEAD, and on 87's round-2; its refs and pr.json stay" \
	"$(git -C "$wt86" rev-parse HEAD) $(git -C "$clone" rev-parse refs/pr-review/h/o/r/87/round-2) $(refs_of "$clone" o/r 86) $(there "$states/h/o/r/86/pr.json")" \
	"$c86 $c86 base head round-1 round-1-base  there"
check "roots: the open PR is kept" "$(line 'h/o/r#87')" "h/o/r#87: kept (open)"
check "roots: an earlier version's worktree whose head only its PR's refs have: left, named" "$(line 'h/o/r#94')" \
	"$(roots_named 94 "$c94")"
check "roots: that head is still its HEAD; its refs and pr.json stay" \
	"$(git -C "$wt94" rev-parse HEAD) $(refs_of "$clone" o/r 94) $(there "$states/h/o/r/94/pr.json")" \
	"$c94 base head round-1 round-1-base  there"
check "roots: control: a commit that a worktree of mine has as its HEAD: removed, my worktree keeps it" \
	"$(line 'h/o/r#88') $(git -C "$t/repos/r-mine88" rev-parse HEAD)" "h/o/r#88: removed (closed): the worktree $wt88, 4 refs $c88"
git -C "$clone" worktree remove "$t/repos/r-mine88"
unset GH_PR_REVIEW_STATE

# A worktree whose folder was deleted outside git, which the clone still lists: its git folder,
# <common>/worktrees/<id>, goes with its registration, and with it its HEAD, its reflogs and its own refs. A commit
# made on its detached HEAD before the folder was deleted (89), or a rebase stopped there (90), leaves the
# registration, named; the commit is still its HEAD, readable by its ID, the rebase still in progress, and the refs and
# pr.json stay. Control (91): a worktree the run made, its folder deleted: its registration removed. The preview says
# the same.
scenario s-gone
for n in 89 90 91; do
	make_pr "$clone" o/r "$n" "feat/gone-$n"
	pr_state o/r "$n" CLOSED
done
gone_wt() { # <N>
	echo "$clone.reviews/h/o/r/feat-gone-$1/$1"
}
wt89=$(gone_wt 89) wt90=$(gone_wt 90) wt91=$(gone_wt 91)
admin89=$(git -C "$wt89" rev-parse --absolute-git-dir) admin90=$(git -C "$wt90" rev-parse --absolute-git-dir)
git -C "$wt89" commit -q --allow-empty -m "mine, on 89's HEAD, its folder then deleted"
c89=$(git -C "$wt89" rev-parse HEAD)
GIT_SEQUENCE_EDITOR="sed -i.bak s/^pick/edit/" git -C "$wt90" rebase -q -i HEAD~1 2>/dev/null
rm -rf "$wt89" "$wt90" "$wt91"
check "gone: fixture: the three folders are gone, still registered; 89's HEAD and 90's rebase in their git folders" \
	"$(there "$wt89") $(registered "$clone" "$wt89") $(registered "$clone" "$wt90") $(registered "$clone" "$wt91") $(git --git-dir="$admin89" rev-parse HEAD) $(there "$admin90/rebase-merge")" \
	"gone registered registered registered $c89 there"
before=$(everything)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "gone: the preview changes nothing" "$(everything)" "$before"
gc
check "gone: the preview's exit code and lines are the run's" "$dry_rc|$preview" "$rc|$(cat "$t/out")"
check "gone: a commit made on its HEAD before its folder was deleted: left, named" "$(line 'h/o/r#89')" \
	"$(printf 'h/o/r#89: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' "$wt89" "$c89" "$(fix "$wt89")")"
check "gone: that commit is still its HEAD, readable by its ID; its registration, refs and pr.json stay" \
	"$(git --git-dir="$admin89" rev-parse HEAD) $(git -C "$clone" log -1 --format=%s "$c89") $(registered "$clone" "$wt89") $(refs_of "$clone" o/r 89) $(there "$states/h/o/r/89/pr.json")" \
	"$c89 mine, on 89's HEAD, its folder then deleted registered base head round-1 round-1-base  there"
check "gone: a rebase stopped there: left, named" "$(line 'h/o/r#90')" \
	"h/o/r#90: failed (closed): the worktree $wt90 was left as it is: an operation is in progress in it (rebase-merge)$(fix "$wt90")"
check "gone: that rebase is still in progress; its registration, refs and pr.json stay" \
	"$(there "$admin90/rebase-merge") $(registered "$clone" "$wt90") $(refs_of "$clone" o/r 90) $(there "$states/h/o/r/90/pr.json")" \
	"there registered base head round-1 round-1-base  there"
check "gone: control: a worktree the run made, its folder deleted: its registration removed" \
	"$(line 'h/o/r#91') $(registered "$clone" "$wt91")" \
	"h/o/r#91: removed (closed): the worktree $wt91 (its folder was already gone), 4 refs none"
unset GH_PR_REVIEW_STATE

# A worktree left for the commits it alone names names each of them, all on its line, however many: the IDs are needed
# to keep them. Four commits made on its detached HEAD (95), all still readable after the run. The preview says the
# same.
scenario s-many
make_pr "$clone" o/r 95 feat/many-95
pr_state o/r 95 CLOSED
wt95=$WORKTREE_DIR
for k in 1 2 3 4; do
	git -C "$wt95" commit -q --allow-empty -m "mine, $k of 4"
done
c95=$(git -C "$wt95" rev-parse HEAD)
ids95="$c95, $(git -C "$wt95" rev-list --reverse HEAD~4..HEAD~1 | paste -sd, - | sed 's/,/, /g')"
gc --dry-run
dry="$rc|$(line 'h/o/r#95')"
gc
check "many: all four commits named, in the preview as in the run" "$dry|$rc|$(line 'h/o/r#95')" \
	"$(printf '1|h/o/r#95: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' "$wt95" "$ids95" "$(fix "$wt95")")|$(printf '1|h/o/r#95: failed (closed): the worktree %s was left as it is: it names commits that are in no ref that stays, in its HEAD, its reflog or its own refs (%s)%s' "$wt95" "$ids95" "$(fix "$wt95")")"
check "many: the four commits are still on its HEAD; its refs and pr.json stay" \
	"$(git -C "$wt95" log --format=%s -4 | paste -sd, -) $(refs_of "$clone" o/r 95) $(there "$states/h/o/r/95/pr.json")" \
	"mine, 4 of 4,mine, 3 of 4,mine, 2 of 4,mine, 1 of 4 base head round-1 round-1-base  there"
unset GH_PR_REVIEW_STATE

# A search for another checkout's .git that fails (find exits non-zero: here a find that fails when
# GC_TEST_FIND_FAIL is set, on a search from ., gc_nested's) leaves the worktree, naming find's error, in the preview
# as in the run.
scenario s-finderr
mkdir -p "$t/findbin"
cat >"$t/findbin/find" <<S
#!/usr/bin/env bash
[[ -z "\${GC_TEST_FIND_FAIL:-}" || "\$1" != . ]] || { echo "find: ./vendor: Input/output error" >&2; exit 1; }
exec $(command -v find) "\$@"
S
chmod +x "$t/findbin/find"
make_pr "$clone" o/r 65 feat/hidden-65
wt65=$WORKTREE_DIR
pr_state o/r 65 CLOSED
GC_TEST_FIND_FAIL=1 PATH="$t/findbin:$PATH" gc --dry-run
dry="$rc|$(line 'h/o/r#65')"
GC_TEST_FIND_FAIL=1 PATH="$t/findbin:$PATH" gc
check "find fails: left, named, in the preview as in the run" "$dry|$rc|$(line 'h/o/r#65')" \
	"1|h/o/r#65: failed (closed): the worktree $wt65 was left as it is: it could not be searched for another checkout's .git: ./vendor: Input/output error|1|h/o/r#65: failed (closed): the worktree $wt65 was left as it is: it could not be searched for another checkout's .git: ./vendor: Input/output error"
check "find fails: the worktree, its refs and pr.json stay" \
	"$(there "$wt65/vendor/g") $(refs_of "$clone" o/r 65) $(there "$states/h/o/r/65/pr.json")" \
	"there base head round-1 round-1-base  there"
unset GH_PR_REVIEW_STATE

# --dry-run and gc on the same state: the preview says what the run then does (its lines, its total, its exit code),
# and what stays. A PR lock folder that is not a lock (a file of mine in it, or a dead run's with one); a dead run's
# lock with an empty lock.takeover (taken over); a clone lock that is not a lock; a dead run's lock whose folder can't
# be changed (its pid file can't be deleted, so it can't be taken over), the PR's (69) or the clone's (70).
scenario s-paired
fresh_pr o/r 42 CLOSED
mkdir "$states/h/o/r/42/lock"
echo mine >"$states/h/o/r/42/lock/notes"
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
fresh_pr o/r 69 CLOSED
mkdir "$states/h/o/r/69/lock"
echo "$dead" >"$states/h/o/r/69/lock/pid"
chmod 500 "$states/h/o/r/69/lock"
make_pr "$clone" o/r 70 feat/seventy
wt70=$WORKTREE_DIR
pr_state o/r 70 CLOSED
mkdir -p "$clone.reviews/.locks/h/o/r/70"
echo "$dead" >"$clone.reviews/.locks/h/o/r/70/pid"
chmod 500 "$clone.reviews/.locks/h/o/r/70"
before=$(cd "$states" && find . | LC_ALL=C sort)
gc --dry-run
dry_rc=$rc
preview=$(sed -e 's/^Dry run, nothing was changed\. //' -e 's/would be removed/removed/' -e 's/would remove/removed/' "$t/out")
check "paired: the preview changes nothing" "$(cd "$states" && find . | LC_ALL=C sort)" "$before"
gc
chmod 700 "$states/h/o/r/55/lock" "$clone3.reviews" "$states/h/o/r/69/lock" "$clone.reviews/.locks/h/o/r/70"
check "paired: the preview's exit code is the run's" "$dry_rc" "$rc"
check "paired: the preview's lines are the run's" "$preview" "$(cat "$t/out")"
check "paired: exit 1" "$rc" 1
check "paired: a lock folder with a file of mine: all stays" "$(names "$states/h/o/r/42") $(names "$states/h/o/r/42/lock")" \
	"lock pr.json  notes "
check "paired: a dead run's lock with a file of mine: the rest stays" "$(names "$states/h/o/r/45") $(names "$states/h/o/r/45/lock")" \
	"lock pr.json  notes "
check "paired: a dead run's lock and an empty lock.takeover: taken over and released, the history stays" \
	"$(names "$states/h/o/r/46")" "pr.json round-2 "
check "paired: a clone lock that is not a lock: the worktree, refs and pr.json stay" \
	"$(there "$wt47/f") $(refs_of "$clone" o/r 47) $(there "$states/h/o/r/47/pr.json")" \
	"there base head round-1 round-1-base  there"
check "paired: the lines" "$(cat "$t/out")" "h/o/r#42: failed (closed): could not take its lock: not a lock folder (it has no pid file, and holds other files); it was left as it is: $states/h/o/r/42/lock
h/o/r#45: failed (closed): could not take its lock: not a lock folder (it holds other files than the pid file of a run that is gone): that pid file was removed, and the other files were left as they are: $states/h/o/r/45/lock
h/o/r#46: removed (closed): nothing to remove
h/o/r#47: failed (closed): nothing was removed: not a lock folder (it has no pid file, and holds other files); it was left as it is: $clone.reviews/.locks/h/o/r/47
h/o/r#55: failed (closed): could not take its lock: could not take the lock: $states/h/o/r/55/lock
h/o/r#56: failed (closed): nothing was removed: could not take the lock, as $clone3.reviews can't be changed: $clone3.reviews/.locks/h/o/r/56
h/o/r#69: failed (closed): could not take its lock: could not remove the lock: $states/h/o/r/69/lock
h/o/r#70: failed (closed): nothing was removed: could not remove the lock: $clone.reviews/.locks/h/o/r/70
8 PRs: 1 removed, 0 kept, 0 skipped, 7 failed."
check "paired: an empty lock that can't be changed: all stays" "$(names "$states/h/o/r/55") [$(names "$states/h/o/r/55/lock")]" \
	"lock pr.json  []"
check "paired: a clone lock that can't be made: the worktree, refs and pr.json stay, no lock made" \
	"$(there "$wt56/f") $(refs_of "$clone3" o/r 56) $(there "$states/h/o/r/56/pr.json") $(there "$clone3.reviews/.locks")" \
	"there base head round-1 round-1-base  there gone"
check "paired: a dead run's read-only PR lock: it stays as it was, no takeover left" \
	"$(names "$states/h/o/r/69") [$(cat "$states/h/o/r/69/lock/pid")]" "lock pr.json  [$dead]"
check "paired: a dead run's read-only clone lock: it stays as it was, and the worktree, refs and pr.json" \
	"$(names "$clone.reviews/.locks/h/o/r/70") $(there "$clone.reviews/.locks/h/o/r/70.takeover") [$(cat "$clone.reviews/.locks/h/o/r/70/pid")] $(there "$wt70/f") $(refs_of "$clone" o/r 70) $(there "$states/h/o/r/70/pr.json")" \
	"pid  gone [$dead] there base head round-1 round-1-base  there"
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

# -u's login, saved in pr.json, is a login of the PR's host (the state folder's), its token the one gh reads for that
# host. A GitHub Enterprise PR reviewed with -u alice: gc reads its state with alice's token there, and removes what it
# can. A github.com PR (a control): alice's github.com login, as before. A pr.json whose login gh has on github.com but
# not on the PR's host (bob: one an earlier version saved, a github.com login): skipped, the host and the login named,
# its state not read, the other PRs still done; exit 1, as for any PR whose state can't be read. The line gh prints
# for a login it has no token for says what gc's says: only gc's is shown. When gh says something else (a config it
# can't read: dave), its words stay, before gc's.
scenario s-hosts
mkdir -p "$states/ghe.example.com/e/r/7" "$states/github.com/g/r/8" "$states/ghe.example.com/e/r/9" \
	"$states/ghe.example.com/e/r/10"
echo '{"user":"alice"}' >"$states/ghe.example.com/e/r/7/pr.json"
echo '{"user":"alice"}' >"$states/github.com/g/r/8/pr.json"
echo '{"user":"bob"}' >"$states/ghe.example.com/e/r/9/pr.json"
echo '{"user":"dave"}' >"$states/ghe.example.com/e/r/10/pr.json"
pr_state e/r 7 MERGED
pr_state g/r 8 OPEN
pr_state e/r 9 MERGED
pr_state e/r 10 MERGED
gc
check "hosts: exit 1 (the login missing on the PR's host)" "$rc" 1
check "hosts: the Enterprise PR: removed" "$(line 'ghe.example.com/e/r#7')" \
	"ghe.example.com/e/r#7: removed (merged): nothing to remove"
check "hosts: the Enterprise PR: alice looked up there, its state read with her token there" \
	"$(grep -c '^-|auth token --hostname ghe.example.com --user alice$' "$t/gh.log")|$(grep -c \
		'^token-alice-ghe|pr view 7 --repo ghe.example.com/e/r --json state' "$t/gh.log")" "1|1"
check "hosts: control: the github.com PR: kept, read with alice's github.com token" \
	"$(line 'github.com/g/r#8')|$(grep -c '^-|auth token --hostname github.com --user alice$' "$t/gh.log")|$(grep -c \
		'^token-alice|pr view 8 --repo github.com/g/r --json state' "$t/gh.log")" "github.com/g/r#8: kept (open)|1|1"
check "hosts: no such login on the PR's host: skipped, the host and the login named, its state not read" \
	"$(line 'ghe.example.com/e/r#9')|$(grep -c 'pr view 9 ' "$t/gh.log")" \
	"ghe.example.com/e/r#9: skipped: could not read its state: no gh login for 'bob' on ghe.example.com — see: gh auth status|0"
check "hosts: gh can't read its config: skipped, gh's error kept before the login's" \
	"$(line 'ghe.example.com/e/r#10')|$(grep -c 'pr view 10 ' "$t/gh.log")" \
	"ghe.example.com/e/r#10: skipped: could not read its state: failed to read configuration: invalid config file \
hosts.yml: invalid yaml; no gh login for 'dave' on ghe.example.com — see: gh auth status|0"
check "hosts: the total" "$(tail -1 "$t/out")" "4 PRs: 1 removed, 1 kept, 2 skipped, 0 failed."
# -u names the login for every PR, each looked up on its own host.
gc --dry-run -u alice
check "hosts: -u alice: each PR's state read with alice's token on its host" \
	"$rc|$(grep '|pr view' "$t/gh.log" | cut -d'|' -f1 | sort -u | paste -sd' ' -)" "0|token-alice token-alice-ghe"
unset GH_PR_REVIEW_STATE
exit "$fail"
