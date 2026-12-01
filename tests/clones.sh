#!/usr/bin/env bash
# Checks normalize_remote and find_clone with real git in a temp folder. No network: https://h/o/r.git
# points at a local bare repo through url.<path>.insteadOf.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
for lib in config state clones common; do
	# shellcheck source=/dev/null
	source "$root/lib/$lib.sh"
done
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
t=$(cd "$t" && pwd -P)
# Before any git command: none of the caller's repository, index or object-store routing (a hook or a task may export
# them), and git settings from this test only, as tests/flow.sh's real_git_env does.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
	GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT \
	"${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
export HOME="$t/home" XDG_STATE_HOME="$t/state" XDG_CONFIG_HOME="$t/config" GIT_CONFIG_GLOBAL="$t/home/.gitconfig"
export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$t/remote.git.insteadOf" GIT_CONFIG_VALUE_0=https://h/o/r.git
unset XDG_CACHE_HOME GH_PR_REVIEW_STATE CLONE_OVERRIDE
mkdir -p "$HOME/repos" "$XDG_CONFIG_HOME/gh-pr-review"
fail=0

check() { # name got want
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
		echo "FAIL $1: got '$2', want '$3'"
		fail=1
	fi
}

# find_clone in this shell (it sets globals); notes go to $t/notes.
pick() { # host owner repo
	find_clone "$@" 2>"$t/notes" && echo "$CLONE_KIND $CLONE_DIR" || echo "error"
}

# ── normalize_remote ──
for url in https://h/o/r https://h/o/r.git https://H/O/R.git/ http://user@h/o/r.git git@h:o/r git@h:o/r.git \
	h:o/r.git ssh://git@h/o/r ssh://git@h/o/r.git ssh://git@h:2222/o/r.git; do
	check "normalize_remote $url" "$(normalize_remote "$url" || true)" h/o/r
done
# An http(s) remote keeps its port, part of the web host's address (a GitHub Enterprise host can be ghe.local:8443),
# but not the scheme's default one. An ssh remote's port is the SSH server's, not the web host's: dropped.
for case in https://ghe.local:8443/o/r.git=ghe.local:8443/o/r https://GHE.local:8443/O/R=ghe.local:8443/o/r \
	https://u:tok@ghe.local:8443/o/r=ghe.local:8443/o/r http://ghe.local:8080/o/r.git=ghe.local:8080/o/r \
	https://ghe.local/o/r.git=ghe.local/o/r https://ghe.local:443/o/r.git=ghe.local/o/r \
	http://ghe.local:80/o/r=ghe.local/o/r ssh://git@ghe.local:2222/o/r.git=ghe.local/o/r \
	git@ghe.local:o/r.git=ghe.local/o/r; do
	check "normalize_remote ${case%%=*}" "$(normalize_remote "${case%%=*}" || true)" "${case#*=}"
done
check "normalize_remote rejects a path" "$(normalize_remote /srv/r.git || echo none)" none
check "normalize_remote rejects a deeper path" "$(normalize_remote https://h/a/o/r.git || echo none)" none

# ── host_key: the host's name in everything kept about a PR on disk ──
# One host, one name: lowercase, without https's default port, but with any other port.
for case in ghe.local=ghe.local ghe.local:443=ghe.local GHE.local:443=ghe.local GHE.LOCAL=ghe.local \
	ghe.local:8443=ghe.local:8443 GHE.local:8443=ghe.local:8443 ghe.local:80=ghe.local:80 github.com=github.com \
	GitHub.com=github.com github.com:443=github.com 10.0.0.1:443=10.0.0.1; do
	check "host_key ${case%%=*}" "$(host_key "${case%%=*}" || echo none)" "${case#*=}"
done
check "host_key: ghe.local:8443 is not ghe.local" \
	"$([[ $(host_key ghe.local:8443) != "$(host_key ghe.local)" ]] && echo apart)" apart
check "host_key: as repo_key gives the host" "$(host_key GHE.local:443)/o/r" "$(repo_key GHE.local:443/O/R)"
for host in "" . .. ghe..local ghe.local/o user@ghe.local ghe.local: ghe.local:x "ghe local" ghe.local:443/; do
	check "host_key rejects '$host'" "$(host_key "$host" || echo none)" none
done

# ── git_url_host: the host of the URL git fetches from ──
# As given, but without https's default port: gh's credential helper finds no login for a host with a port. Any other
# port stays, and so do capitals (gh's helper finds ghe.local's login for GHE.local).
for case in GHE.local:443=GHE.local ghe.local:443=ghe.local GHE.local=GHE.local ghe.local:8443=ghe.local:8443 \
	GHE.local:8443=GHE.local:8443 ghe.local:1443=ghe.local:1443 ghe.local:4430=ghe.local:4430 github.com=github.com; do
	check "git_url_host ${case%%=*}" "$(git_url_host "${case%%=*}" || echo none)" "${case#*=}"
done

# ── a bare "remote" and clones ──
git init -q -b main "$t/seed"
git -C "$t/seed" commit -q --allow-empty -m one
git -C "$t/seed" commit -q --allow-empty -m two
git init -q --bare -b main "$t/remote.git"
git -C "$t/remote.git" config uploadpack.allowFilter true
git -C "$t/seed" push -q "$t/remote.git" main

clone() { # dir [git clone options]
	git clone -q "${@:2}" https://h/o/r.git "$1"
}
fetched() { # dir YYYYMMDDhhmm
	touch -t "$2" "$1/.git/FETCH_HEAD"
}
clone "$HOME/repos/a/r"
fetched "$HOME/repos/a/r" 202001010000
clone "$HOME/repos/b/c/r2"
fetched "$HOME/repos/b/c/r2" 202101010000
clone "$HOME/repos/shallow" --depth 1
fetched "$HOME/repos/shallow" 203001010000
clone "$HOME/repos/partial" --filter=blob:none
fetched "$HOME/repos/partial" 203001010000
git init -q "$HOME/repos/other"
git -C "$HOME/repos/other" remote add origin https://h/o/other.git
mkdir -p "$HOME/repos/other/.git" && touch -t 203001010000 "$HOME/repos/other/.git/FETCH_HEAD"
clone "$HOME/repos/sparse"
git -C "$HOME/repos/sparse" sparse-checkout set a
fetched "$HOME/repos/sparse" 203001010000
sparse_state() {
	git -C "$HOME/repos/sparse" config --list --local
	git -C "$HOME/repos/sparse" config --list --worktree
	cat "$HOME/repos/sparse/.git/info/sparse-checkout"
	git -C "$HOME/repos/sparse" status --porcelain
	ls -a "$HOME/repos/sparse"
}
sparse_before=$(sparse_state)
clone "$HOME/repos/deep/node_modules/r"
fetched "$HOME/repos/deep/node_modules/r" 203001010000
clone "$HOME/repos/x.reviews/r"
fetched "$HOME/repos/x.reviews/r" 203001010000

check "scan: newest FETCH_HEAD wins" "$(pick h o r)" "scan $HOME/repos/b/c/r2"
check "scan: shallow clone skipped, with the reason" "$(grep -c "skipping $HOME/repos/shallow: shallow clone" "$t/notes")" 1
check "scan: partial clone skipped, with the reason" "$(grep -c "skipping $HOME/repos/partial: partial clone" "$t/notes")" 1
check "scan: sparse clone skipped, with the reason" "$(grep -c "skipping $HOME/repos/sparse: sparse checkout" "$t/notes")" 1
check "scan: the sparse clone stays sparse and unchanged" "$(sparse_state)" "$sparse_before"
check "scan: the pick goes to clones.json" "$(jq -r '."h/o/r"' "$XDG_STATE_HOME/gh-pr-review/clones.json")" "$HOME/repos/b/c/r2"
check "scan: host, owner and repo are case-insensitive" "$(pick H O R)" "scan $HOME/repos/b/c/r2"

fetched "$HOME/repos/a/r" 202201010000
check "clones.json: kept while its remote matches" "$(pick h o r)" "scan $HOME/repos/b/c/r2"
git -C "$HOME/repos/b/c/r2" remote set-url origin https://h/o/other.git
check "clones.json: dropped when the remote no longer matches" "$(pick h o r)" "scan $HOME/repos/a/r"

# A clone whose matching remote is not origin (a fork setup).
clone "$HOME/repos/fork"
git -C "$HOME/repos/fork" remote rename origin upstream
git -C "$HOME/repos/fork" remote add origin git@h:me/r.git
fetched "$HOME/repos/fork" 202501010000
rm "$XDG_STATE_HOME/gh-pr-review/clones.json"
check "scan: matching remote not called origin" "$(pick h o r)" "scan $HOME/repos/fork"

# ── config ──
# shellcheck disable=SC2088 # a literal ~ in the config file
jq -n '{clones: {"H/O/R": "~/repos/a/r"}}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "config: the clones entry wins" "$(pick h o r)" "config $HOME/repos/a/r"
jq -n '{clones: {"h/o/r": "~/repos/shallow"}}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "config: a shallow entry is skipped" "$(pick h o r)" "scan $HOME/repos/fork"
check "config: the skip names the reason" "$(grep -c "skipping the configured clone $HOME/repos/shallow: shallow clone" "$t/notes")" 1
echo '{' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "config: an invalid file is an error" "$(pick h o r)" error
check "config: the error names the file" "$(grep -c "invalid config file (not one JSON object): $XDG_CONFIG_HOME/gh-pr-review/config.json" "$t/notes")" 1
# A config without roots, or with roots null, keeps the ~/repos scan (an explicit [] turns it off: at the end).
for cfg in '{clones: {"h/o/other": "~/repos/other"}}' '{roots: null}'; do
	rm -f "$XDG_STATE_HOME/gh-pr-review/clones.json"
	jq -n "$cfg" >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
	check "config $cfg: the ~/repos scan" "$(pick h o r)" "scan $HOME/repos/fork"
done

clone "$t/old-partial"
git -C "$t/old-partial" config extensions.partialClone origin
check "partial clone by extensions.partialClone (older git)" "$(clone_problem "$t/old-partial")" "partial clone"
check "a plain clone has no problem" "$(clone_problem "$HOME/repos/a/r")" ""
check "a missing folder is not a repo" "$(clone_problem "$t/nope")" "not a git repository"

# ── override ──
# shellcheck disable=SC2034 # read by find_clone
rm "$XDG_CONFIG_HOME/gh-pr-review/config.json"
CLONE_OVERRIDE="$HOME/repos/a/r/"
check "override wins" "$(pick h o r)" "override $HOME/repos/a/r"
check "override: a matching remote, no note" "$(cat "$t/notes")" ""
check "override: another repo, with a note" "$(pick h o x) $(grep -c "no remote of $HOME/repos/a/r points at h/o/x" "$t/notes")" "override $HOME/repos/a/r 1"
export CLONE_OVERRIDE="$HOME/repos/shallow"
check "override: a shallow clone is an error" "$(pick h o r)" error
check "override: the error says why" "$(grep -c "shallow clone" "$t/notes")" 1

# ── a folder in a clone, a linked worktree, a .git folder, a bare repo: the main clone, never a folder inside one ──
mkdir -p "$HOME/repos/a/r/src/deep"
CLONE_OVERRIDE="$HOME/repos/a/r/src/deep"
check "override, a subfolder: the clone's top folder" "$(pick h o r)" "override $HOME/repos/a/r"
check "override, a subfolder: a note names both" "$(grep -c "Note: --clone $HOME/repos/a/r/src/deep is in the clone $HOME/repos/a/r; using that" "$t/notes")" 1
git -C "$HOME/repos/a/r" worktree add -q --detach "$t/linked-a"
CLONE_OVERRIDE="$t/linked-a"
check "override, a linked worktree: its main clone" "$(pick h o r)" "override $HOME/repos/a/r"
CLONE_OVERRIDE="$t/linked-a/"
check "override, a linked worktree with a trailing slash: its main clone" "$(pick h o r)" "override $HOME/repos/a/r"
CLONE_OVERRIDE="$HOME/repos/a/r/.git"
check "override, the .git folder: the clone" "$(pick h o r)" "override $HOME/repos/a/r"
git clone -q --bare https://h/o/r.git "$t/bare.git"
CLONE_OVERRIDE="$t/bare.git"
check "override, a bare repo: itself, no note" "$(pick h o r) $(wc -c <"$t/notes" | tr -d ' ')" "override $t/bare.git 0"
CLONE_OVERRIDE="$t/bare.git/refs/heads"
check "override, a folder of a bare repo: the bare repo" "$(pick h o r)" "override $t/bare.git"
mkdir -p "$t/plain"
CLONE_OVERRIDE="$t/plain"
check "override, not in a repo: an error" "$(pick h o r) $(grep -c "not a git repository" "$t/notes")" "error 1"
CLONE_OVERRIDE="$HOME/repos/sparse"
check "override: a sparse clone is an error, with the reason" "$(pick h o r) $(grep -c "sparse checkout" "$t/notes")" "error 1"
check "override: the sparse clone stays sparse and unchanged" "$(sparse_state)" "$sparse_before"
unset CLONE_OVERRIDE
# GIT_CONFIG from the caller: `git config` reads that file only, while checkout still takes the clone's sparse
# patterns. The run unsets it (git_env_clear): the sparse clone is still refused, a plain one still found.
gc_pick() { # <override or ""> host owner repo: pick with GIT_CONFIG=/dev/null exported, after git_env_clear
	export GIT_CONFIG=/dev/null CLONE_OVERRIDE=$1
	[[ -n "$1" ]] || unset CLONE_OVERRIDE
	git_env_clear
	pick "${@:2}"
}
check "GIT_CONFIG=/dev/null: --clone of a sparse clone is still an error" \
	"$(gc_pick "$HOME/repos/sparse" h o r) $(grep -c "sparse checkout" "$t/notes")" "error 1"
check "GIT_CONFIG=/dev/null: --clone of a plain clone, no note" \
	"$(gc_pick "$HOME/repos/a/r" h o r) $(wc -c <"$t/notes" | tr -d ' ')" "override $HOME/repos/a/r 0"
jq -n '{clones: {"h/o/r": "~/repos/sparse"}, roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "GIT_CONFIG=/dev/null: a configured sparse clone is still skipped" \
	"$(
		gc_pick "" h o r >/dev/null
		grep -c "skipping the configured clone $HOME/repos/sparse: sparse checkout" "$t/notes"
	)" 1
rm "$XDG_CONFIG_HOME/gh-pr-review/config.json"
# shellcheck disable=SC2088 # a literal ~ in the config file
jq -n '{clones: {"h/o/r": "~/repos/a/r/src"}}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "config, a subfolder: the clone's top folder" "$(pick h o r)" "config $HOME/repos/a/r"
check "config, a subfolder: a note" "$(grep -c "the configured clone $HOME/repos/a/r/src is in the clone $HOME/repos/a/r" "$t/notes")" 1
jq -n --arg p "$t/linked-a" '{clones: {"h/o/r": $p}}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "config, a linked worktree: its main clone" "$(pick h o r)" "config $HOME/repos/a/r"
rm "$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "clone_problem: a subfolder is not a clone's top folder" "$(clone_problem "$HOME/repos/a/r/src")" "not the top folder of a clone (that is $HOME/repos/a/r)"
check "clone_problem: a linked worktree is not either" "$(clone_problem "$t/linked-a")" "not the top folder of a clone (that is $HOME/repos/a/r)"
check "clone_problem: a bare repo is fine" "$(clone_problem "$t/bare.git")" ""
jq -n --arg p "$HOME/repos/a/r/src" '{"h/o/r": $p}' >"$XDG_STATE_HOME/gh-pr-review/clones.json"
check "clones.json: a subfolder is not used" "$(pick h o r)" "scan $HOME/repos/fork"

# ── roots without a match: the cache clone ──
mkdir -p "$t/roots2/deep/node_modules" "$t/roots2/y.reviews"
git -C "$HOME/repos/a/r" worktree add -q --detach "$t/roots2/linked"
clone "$t/roots2/deep/node_modules/r"
clone "$t/roots2/y.reviews/r"
clone "$t/roots2/shallow" --depth 1
jq -n --arg r "$t/roots2" '{roots: [$r]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
rm "$XDG_STATE_HOME/gh-pr-review/clones.json"
cache="$HOME/.cache/gh-pr-review/clones/h/o/r"
check "no main clone in roots: the cache clone" "$(umask 022 && pick h o r)" "cache $cache"
check "cache clone is bare" "$(git -C "$cache" rev-parse --is-bare-repository)" true
check "cache clone has the remote's branches" "$(git -C "$cache" rev-parse main)" "$(git -C "$t/seed" rev-parse main)"
check "the shallow skip is noted before the fallback" "$(grep -c "skipping $t/roots2/shallow: shallow clone" "$t/notes")" 1
# shellcheck disable=SC2012 # the mode column only
mode() { ls -ld "$1" | cut -c1-10; }
check "cache clone: the cache folder is 0700 under umask 022" "$(mode "$HOME/.cache/gh-pr-review")" drwx------
check "cache clone: its folders are 0700" "$(mode "$HOME/.cache/gh-pr-review/clones/h/o") $(mode "$cache")" "drwx------ drwx------"
check "cache clone: its files are not group or other readable" "$(mode "$cache/config")" -rw-------
check "the cache clone is not remembered" "$(jq -r '."h/o/r" // "none"' "$XDG_STATE_HOME/gh-pr-review/clones.json" 2>/dev/null || echo none)" none
check "cache clone reused" "$(GIT_CONFIG_VALUE_0=https://nowhere/x.git pick h o r)" "cache $cache"
chmod 755 "$HOME/.cache/gh-pr-review"
check "cache clone reused: an existing cache folder at 0755 is made 0700" "$(
	umask 022 && pick h o r >/dev/null
	mode "$HOME/.cache/gh-pr-review"
)" drwx------
jq -n '{roots: ["~/nope"]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "missing root: the cache clone" "$(pick h o r)" "cache $cache"
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "roots []: no scan of ~/repos, the cache clone" "$(pick h o r)" "cache $cache"

# A clone inside another clone's working tree: its .reviews folder would land there, so it is skipped.
git init -q "$t/roots3/outer"
clone "$t/roots3/outer/vendor/r"
jq -n --arg r "$t/roots3" '{roots: [$r]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a clone inside a working tree: skipped, the cache clone" "$(pick h o r)" "cache $cache"
check "a clone inside a working tree: the note names both" "$(grep -c "skipping $t/roots3/outer/vendor/r: inside the working tree of $t/roots3/outer" "$t/notes")" 1
# One below a .git that git cannot read (a linked worktree whose clone is gone): git sees no working tree there, so
# only the .git says it; skipped the same way, for the cache clone, rather than refused later by the review worktree.
mkdir -p "$t/roots4/outer"
echo "gitdir: $t/gone/.git/worktrees/outer" >"$t/roots4/outer/.git"
clone "$t/roots4/outer/vendor/r"
jq -n --arg r "$t/roots4" '{roots: [$r]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a clone below a .git git cannot read: skipped, the cache clone" "$(pick h o r)" "cache $cache"
check "a clone below a .git git cannot read: the note names it" \
	"$(grep -c "skipping $t/roots4/outer/vendor/r: below $t/roots4/outer, which has a .git" "$t/notes")" 1

# ── making the cache clone: one run at a time, moved into place once complete ──
# Two first-time reviews of the repo at once (two PRs: their PR locks differ). A git whose clone takes a second makes
# both see no cache clone; one of them makes it, the other waits for it and uses it.
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
mkdir -p "$t/slowbin"
real_git=$(command -v git)
cat >"$t/slowbin/git" <<S
#!/usr/bin/env bash
case " \$* " in *" clone "*) echo clone >>"$t/clones.log"; echo "pid \$PPID: git \$*" >>"$t/clones.detail"; sleep 1 ;; esac
exec "$real_git" "\$@"
S
chmod +x "$t/slowbin/git"
lookup() { # <cache-home> <out>: find_clone h o r in a new process, with the slow git
	PATH="$t/slowbin:$PATH" XDG_CACHE_HOME="$1" bash -c 'for lib in config state clones; do source "$1/lib/$lib.sh"; done
		find_clone h o r && echo "$CLONE_KIND $CLONE_DIR"' _ "$root" >"$2" 2>&1 && echo rc=0 >>"$2" || echo "rc=$?" >>"$2"
}
lookup "$t/cache2" "$t/l1" &
lookup "$t/cache2" "$t/l2" &
wait
cache2="$t/cache2/gh-pr-review/clones/h/o/r"
check "two first-time lookups at once: both succeed, with the cache clone" \
	"$(grep -h -e '^cache' -e '^rc=' "$t/l1" "$t/l2" | paste -sd' ' -)" "cache $cache2 rc=0 cache $cache2 rc=0"
check "two first-time lookups at once: one clone" "$(grep -c clone "$t/clones.log")" 1
check "two first-time lookups at once: the clone is complete" "$(git -C "$cache2" rev-parse main)" "$(git -C "$t/seed" rev-parse main)"
check "two first-time lookups at once: no lock or temporary clone left" \
	"locks: $(ls -A "$t/cache2/gh-pr-review/locks/h/o" 2>&1), clones: $(ls -A "$t/cache2/gh-pr-review/clones/h/o")" "locks: , clones: r"
# On a failure, what each lookup printed and the clones git was asked for.
if [[ "$(grep -c clone "$t/clones.log")" != 1 ]] || grep -q '^rc=[^0]' "$t/l1" "$t/l2"; then
	for f in l1 l2 clones.detail; do sed "s|^|    $f: |" "$t/$f"; done
fi

# A cache clone left half-made (an older run killed while cloning into place, a folder made by hand) is not used.
half() { # <cache-home> <what it is>
	check "a half-made cache clone ($2): refused" "$(XDG_CACHE_HOME="$1" pick h o r)" error
	check "a half-made cache clone ($2): reported" \
		"$(grep -c "^Error: $1/gh-pr-review/clones/h/o/r is not a usable cache clone of h/o/r" "$t/notes")" 1
	check "a half-made cache clone ($2): left as it is" "$([[ -d "$1/gh-pr-review/clones/h/o/r" ]] && echo there)" there
}
mkdir -p "$t/cache3/gh-pr-review/clones/h/o/r"
half "$t/cache3" "an empty folder"
git init -q --bare "$t/cache4/gh-pr-review/clones/h/o/r"
git -C "$t/cache4/gh-pr-review/clones/h/o/r" config remote.origin.url https://h/o/r.git
half "$t/cache4" "a repository without commits"
git clone -q https://h/o/r.git "$t/cache5/gh-pr-review/clones/h/o/r"
half "$t/cache5" "not bare"
git clone -q --bare https://h/o/r.git "$t/cache6/gh-pr-review/clones/h/o/r"
git -C "$t/cache6/gh-pr-review/clones/h/o/r" config remote.origin.url https://h/x/y.git
half "$t/cache6" "of another repo"
# A temporary clone in the lock of a run that was killed while cloning (as an earlier version made it): a lock holds
# its pid file alone, so this folder is not taken over. The run is refused, with an error that names it; the dead
# run's pid file is removed, and the temporary clone left as it is. Once it is removed by hand, the cache clone is made.
dead=$(bash -c 'echo $$')
lock7="$t/cache7/gh-pr-review/locks/h/o/r"
mkdir -p "$lock7/clone"
echo partial >"$lock7/clone/HEAD"
echo "$dead" >"$lock7/pid"
check "a killed run's lock and temporary clone: not taken over, refused" \
	"$(XDG_CACHE_HOME="$t/cache7" pick h o r)" error
check "a killed run's lock and temporary clone: the error names it" "$(grep -cF \
	"the other files were left as they are: $lock7" "$t/notes")" 1
check "a killed run's lock and temporary clone: its pid file removed, the clone left, no cache clone made" \
	"$(ls -A "$lock7") $(cat "$lock7/clone/HEAD") $(ls -A "$t/cache7/gh-pr-review/clones/h/o")" "clone partial "
rm -rf "$lock7"
check "a killed run's lock and temporary clone: once removed by hand, the cache clone made" \
	"$(XDG_CACHE_HOME="$t/cache7" pick h o r)" "cache $t/cache7/gh-pr-review/clones/h/o/r"
# A lock folder without a pid file that holds a clone is not a lock (a lock is only its pid file): refused, with an
# error that names it, and left as it is.
lock8="$t/cache8/gh-pr-review/locks/h/o/r"
mkdir -p "$lock8/clone"
echo partial >"$lock8/clone/HEAD"
check "a lock without a pid file that holds a clone: refused" "$(XDG_CACHE_HOME="$t/cache8" pick h o r)" error
check "a lock without a pid file that holds a clone: the error names it" "$(grep -cxF \
	"Error: not a lock folder (it has no pid file, and holds other files); it was left as it is: $lock8" "$t/notes")" 1
check "a lock without a pid file that holds a clone: left as it is, no cache clone made" \
	"$(ls -A "$lock8") $(cat "$lock8/clone/HEAD") $(ls -A "$t/cache8/gh-pr-review/clones/h/o")" "clone partial "
# ── a host with a port (GitHub Enterprise at ghe.local:8443) ──
# The key keeps the port, and so does an https remote. An ssh remote names the host without the web port (its port, if
# any, is the SSH server's): it matches a key on the host, whatever the key's port.
remote_dir() { # <dir> <url>
	git init -q --bare "$1"
	git -C "$1" config remote.origin.url "$2"
}
for case in "https://ghe.local:8443/o/r.git ghe.local:8443/o/r yes" "https://ghe.local/o/r.git ghe.local:8443/o/r no" \
	"https://ghe.local:8444/o/r.git ghe.local:8443/o/r no" "https://ghe.local:8443/o/r.git ghe.local/o/r no" \
	"ssh://git@ghe.local:2222/o/r.git ghe.local:8443/o/r yes" "git@ghe.local:o/r.git ghe.local:8443/o/r yes" \
	"git@ghe.local:o/x.git ghe.local:8443/o/r no" "git@other:o/r.git ghe.local:8443/o/r no"; do
	read -r url key want <<<"$case"
	rm -rf "$t/match"
	remote_dir "$t/match" "$url"
	check "clone_matches: $url for $key" "$(clone_matches "$t/match" "$key" && echo yes || echo no)" "$want"
done
git clone -q --bare "$t/remote.git" "$t/port-bare"
git -C "$t/port-bare" config remote.origin.url https://ghe.local:8443/o/r.git
check "cache_clone_problem: a bare clone of https://ghe.local:8443/o/r.git is fine" \
	"$(cache_clone_problem "$t/port-bare" ghe.local:8443/o/r)" ""
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_1="url.file://$t/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_1=https://ghe.local:8443/o/r.git
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a host with a port: the cache clone is made and used" "$(XDG_CACHE_HOME="$t/cache10" pick ghe.local:8443 o r)" \
	"cache $t/cache10/gh-pr-review/clones/ghe.local:8443/o/r"
check "a host with a port: the cache clone is used again" "$(XDG_CACHE_HOME="$t/cache10" pick ghe.local:8443 o r)" \
	"cache $t/cache10/gh-pr-review/clones/ghe.local:8443/o/r"
git clone -q https://ghe.local:8443/o/r.git "$t/roots4/ghe/r"
jq -n --arg r "$t/roots4" '{roots: [$r]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a host with a port: a clone with that https remote is found by the scan" \
	"$(XDG_CACHE_HOME="$t/cache11" pick ghe.local:8443 o r)" "scan $t/roots4/ghe/r"
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
# A host with the https default port spelled out (GH_HOST_NAME=ghe.local:443) is the same web host as without it: the
# key drops it, as normalize_remote does for a remote, wherever a key is compared or names a folder. Distinct other
# ports stay distinct.
# The controls pass before and after.
for case in "https://ghe.local/o/r.git ghe.local:443/o/r yes" "https://ghe.local:443/o/r.git ghe.local:443/o/r yes" \
	"control:https://ghe.local:443/o/r.git ghe.local/o/r yes" "control:git@ghe.local:o/r.git ghe.local:443/o/r yes" \
	"control:https://ghe.local:8443/o/r.git ghe.local:443/o/r no" \
	"control:https://ghe.local:9443/o/r.git ghe.local:8443/o/r no" \
	"control:https://ghe.local:8443/o/r.git ghe.local:9443/o/r no"; do
	read -r url key want <<<"$case"
	label=
	[[ "$url" != control:* ]] || label="control: "
	url=${url#control:}
	rm -rf "$t/match"
	remote_dir "$t/match" "$url"
	check "clone_matches: $label$url for $key" "$(clone_matches "$t/match" "$key" && echo yes || echo no)" "$want"
done
git -C "$t/port-bare" config remote.origin.url https://ghe.local:443/o/r.git
check "cache_clone_problem: a bare clone of https://ghe.local:443/o/r.git, for ghe.local:443/o/r, is fine" \
	"$(cache_clone_problem "$t/port-bare" ghe.local:443/o/r)" ""
export GIT_CONFIG_COUNT=5 GIT_CONFIG_KEY_2="url.file://$t/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_2=https://ghe.local:443/o/r.git GIT_CONFIG_KEY_3="url.file://$t/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_3=https://ghe.local:9443/o/r.git GIT_CONFIG_KEY_4="url.file://$t/remote.git.insteadOf" \
	GIT_CONFIG_VALUE_4=https://ghe.local/o/r.git
check "a host with :443: the cache clone is made (named without the port) and used" \
	"$(XDG_CACHE_HOME="$t/cache15" pick ghe.local:443 o r)" "cache $t/cache15/gh-pr-review/clones/ghe.local/o/r"
check "a host with :443: the cache clone's remote keeps the URL it was cloned from" \
	"$(git -C "$t/cache15/gh-pr-review/clones/ghe.local/o/r" config remote.origin.url)" https://ghe.local:443/o/r.git
check "a host with :443: the cache clone is used again, no error" \
	"$(XDG_CACHE_HOME="$t/cache15" pick ghe.local:443 o r) [$(cat "$t/notes")]" \
	"cache $t/cache15/gh-pr-review/clones/ghe.local/o/r []"
check "a host with :443: it is the cache clone of the host without the port too, not made again" \
	"$(XDG_CACHE_HOME="$t/cache15" pick ghe.local o r) $(grep -c "making a cache clone" "$t/notes")" \
	"cache $t/cache15/gh-pr-review/clones/ghe.local/o/r 0"
check "a host given as host_key gives it, with the URL as given: the cache clone of the host without the port" \
	"$(XDG_CACHE_HOME="$t/cache17" pick "$(host_key ghe.local:443)" o r https://ghe.local:443/o/r.git)" \
	"cache $t/cache17/gh-pr-review/clones/ghe.local/o/r"
check "a host given as host_key gives it: the cache clone is made from the URL as given" \
	"$(git -C "$t/cache17/gh-pr-review/clones/ghe.local/o/r" config remote.origin.url)" https://ghe.local:443/o/r.git
# Controls (pass before and after): :9443 and :8443 have a cache clone each.
check "a host with :9443: control: another cache clone than :8443's" \
	"$(XDG_CACHE_HOME="$t/cache10" pick ghe.local:9443 o r)" "cache $t/cache10/gh-pr-review/clones/ghe.local:9443/o/r"
check "a host with :9443: control: both cache clones there" \
	"$(cd "$t/cache10/gh-pr-review/clones" && find . -mindepth 3 -maxdepth 3 | LC_ALL=C sort | paste -sd' ' -)" \
	"./ghe.local:8443/o/r ./ghe.local:9443/o/r"
# The scan, clones.json and the config's clones map compare the key without :443 too.
git clone -q https://ghe.local/o/r.git "$t/roots5/ghe/r"
jq -n --arg r "$t/roots5" '{roots: [$r]}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a host with :443: a clone with a remote without the port is found by the scan" \
	"$(XDG_CACHE_HOME="$t/cache16" pick ghe.local:443 o r)" "scan $t/roots5/ghe/r"
check "a host with :443: the scan's pick is remembered under the key without the port" \
	"$(jq -r '."ghe.local/o/r" // "none"' "$XDG_STATE_HOME/gh-pr-review/clones.json")" "$t/roots5/ghe/r"
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a host with :443: the remembered clone is used" "$(XDG_CACHE_HOME="$t/cache16" pick ghe.local:443 o r)" \
	"scan $t/roots5/ghe/r"
jq -n --arg p "$t/roots5/ghe/r" '{roots: [], clones: {"GHE.local:443/o/r": $p}}' \
	>"$XDG_CONFIG_HOME/gh-pr-review/config.json"
check "a host with :443: a clones map key with :443 is the host's without it" \
	"$(XDG_CACHE_HOME="$t/cache16" pick ghe.local o r)" "config $t/roots5/ghe/r"
jq -n '{roots: []}' >"$XDG_CONFIG_HOME/gh-pr-review/config.json"

# ── where the cache clone is made ──
# Beside its final place, in a folder whose name (with a ~) is never a key or a repo name, so that moving it into place
# is a rename, never a copy across file systems that a lookup could see half done; not in the lock folder.
mkdir -p "$t/stagebin"
cat >"$t/stagebin/git" <<'S'
#!/usr/bin/env bash
case " $* " in *" clone "*)
	echo "dest ${!#}" >>"$STAGE_LOG"
	[[ -z "${STAGE_FAIL:-}" ]] || { mkdir -p "${!#}/objects"; exit 1; }
	;;
esac
exec "$REAL_GIT" "$@"
S
chmod +x "$t/stagebin/git"
staged() { # <cache-home> [fail]: pick h o r with the recording git
	: >"$t/stage.log"
	PATH="$t/stagebin:$PATH" STAGE_LOG="$t/stage.log" REAL_GIT="$real_git" STAGE_FAIL="${2:-}" XDG_CACHE_HOME="$1" \
		pick h o r
}
c12="$t/cache12/gh-pr-review/clones/h/o"
check "the cache clone: made and used" "$(staged "$t/cache12")" "cache $c12/r"
dest=$(sed -n 's/^dest //p' "$t/stage.log")
check "the cache clone: cloned beside its place, under a name with a ~" \
	"$([[ "$(dirname "$dest")" == "$c12" && "$(basename "$dest")" == "r~"* ]] && echo beside || echo "$dest")" beside
check "the cache clone: nothing else left beside it" "$(ls -A "$c12")" r
# A temporary clone left by a run killed while cloning: removed by the next run that makes the cache clone.
c13="$t/cache13/gh-pr-review/clones/h/o"
mkdir -p "$c13/r~clone.left1/objects" "$c13/r~clone.left2"
check "a killed run's temporary clone: the cache clone made" "$(staged "$t/cache13")" "cache $c13/r"
check "a killed run's temporary clone: removed" "$(ls -A "$c13")" r
# A clone that fails: its temporary clone is removed.
c14="$t/cache14/gh-pr-review/clones/h/o"
check "a failed clone: refused" "$(staged "$t/cache14" fail)" error
check "a failed clone: nothing left of it" "$(ls -A "$c14") $(ls -A "$t/cache14/gh-pr-review/locks/h/o")" " "

# A cache clone made, whose lock can't be removed (its folder became read-only meanwhile): the clone is used, and the
# lock is reported.
if [[ $(id -u) == 0 ]]; then
	echo "skip a cache lock that can't be removed: running as root"
else
	mkdir -p "$t/robin"
	cat >"$t/robin/git" <<S
#!/usr/bin/env bash
case " \$* " in *" clone "*) chmod 500 "$t/cache9/gh-pr-review/locks/h/o" ;; esac
exec "$real_git" "\$@"
S
	chmod +x "$t/robin/git"
	check "a cache lock that can't be removed: the cache clone is used" \
		"$(PATH="$t/robin:$PATH" XDG_CACHE_HOME="$t/cache9" pick h o r)" "cache $t/cache9/gh-pr-review/clones/h/o/r"
	check "a cache lock that can't be removed: reported" \
		"$(grep -cxF "Error: could not remove the lock: $t/cache9/gh-pr-review/locks/h/o/r" "$t/notes")" 1
	chmod 700 "$t/cache9/gh-pr-review/locks/h/o"
fi
exit "$fail"
