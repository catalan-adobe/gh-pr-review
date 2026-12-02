#!/usr/bin/env bash
# Runs the README's `status --short` recipes (Status, "In a shell prompt or a status bar") as they are written: the
# prompt snippet in bash and zsh (when installed), the starship module's commands and tmux's #() with sh. HOME is a
# temporary folder where this checkout's script sits as gh installs it, with a state folder holding a cache or none;
# a gh on PATH fails the test when called.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out and err.
# shellcheck disable=SC2016,SC2034
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$t"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
fail=0
out="" err=""
unset GH_PR_REVIEW_STATE XDG_STATE_HOME ZDOTDIR ENV BASH_ENV
export HOME="$t/home" LANG=C.UTF-8 LC_ALL=
mkdir -p "$HOME/.local/share/gh/extensions" "$t/bin"
printf '#!/bin/sh\necho "gh $*" >>"%s/gh.log"\nexit 1\n' "$t" >"$t/bin/gh"
chmod 755 "$t/bin/gh"
export PATH="$t/bin:$PATH"

expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n--- stderr\n%s\n' "$out" "$err" | sed 's/^/     | /'
		fail=1
	fi
}
# The README's fenced block whose first line is <line>, without the fences.
block() { # <first line>
	awk -v first="$1" '
		/^```/ { if (inside) exit; pending = 1; next }
		pending && $0 == first { inside = 1 }
		{ pending = 0 }
		inside { print }
	' "$root/README.md"
}
installed() { ln -s "$root" "$HOME/.local/share/gh/extensions/gh-pr-review"; }
uninstalled() { rm -f "$HOME/.local/share/gh/extensions/gh-pr-review"; }
cache() { # [short line]: a cache whose first line is it, or none
	rm -rf "$HOME/.local/state"
	[[ $# -eq 0 ]] || {
		mkdir -p "$HOME/.local/state/gh-pr-review"
		printf '{"short":"%s",\n"format":0}\n' "$1" >"$HOME/.local/state/gh-pr-review/status-cache.json"
	}
}

prompt=$(block '# ~/.bashrc or ~/.zshrc')
starship=$(block '# ~/.config/starship.toml')
tmux=$(block '# ~/.tmux.conf')
expect "README: the three recipes are there" \
	'[[ $prompt == *"pr_review_short()"* && $starship == *"[custom.pr_review]"* && $tmux == *"status-right"* ]]'

# The prompt: PS1 'X> ' before the snippet, then expanded as the shell would (its command substitution run).
shells=("$BASH")
[[ -x /bin/bash && /bin/bash != "$BASH" ]] && shells+=(/bin/bash)
if command -v zsh >/dev/null; then shells+=("$(command -v zsh)"); else echo "skip zsh: not installed"; fi
for sh in "${shells[@]}"; do
	name="${sh##*/} $("$sh" -c 'echo "${BASH_VERSION:-$ZSH_VERSION}"' | cut -d. -f1-2)"
	ps1() { # (a non-interactive bash has no PS1 of the environment's: set in the script)
		out=$("$sh" -c "PS1='X> '"$'\n'"$prompt"$'\n''eval "printf %s \"$PS1\""' 2>"$t/err") || out="rc $?"
		err=$(cat "$t/err")
	}
	installed
	cache '⚑4 ✓1'
	ps1
	expect "$name prompt: the counts and a space before the prompt" '[[ $out == "⚑4 ✓1 X> " && -z $err ]]'
	cache
	ps1
	expect "$name prompt: no cache, the prompt alone" '[[ $out == "X> " && -z $err ]]'
	uninstalled
	cache '⚑4 ✓1'
	ps1
	expect "$name prompt: gh-pr-review not installed, the prompt alone, no error" '[[ $out == "X> " && -z $err ]]'
done

# Starship runs `when`, then `command`, with sh; tmux runs #() with sh.
when=$(sed -n 's/^when = "\(.*\)"$/\1/p' <<<"$starship")
command=$(sed -n 's/^command = "\(.*\)"$/\1/p' <<<"$starship")
installed
cache '⚑2 ✗'
out=$(sh -c "$when" 2>&1 && sh -c "$command" 2>&1) || out="rc $?"
expect "starship: shown, with the counts" '[[ $out == "⚑2 ✗" ]]'
uninstalled
out=$(sh -c "$when" 2>&1) && out="shown" || out="hidden $?"
expect "starship: hidden when gh-pr-review is not installed" '[[ $out == "hidden 1" ]]'

hash_cmd=$(sed -n "s/^set -g status-right '#(\(.*\)) .*'$/\1/p" <<<"$tmux")
expect "tmux: a status interval" '[[ $tmux == *"set -g status-interval "[0-9]* ]]'
installed
cache '⚑4 ✓1'
out=$(sh -c "$hash_cmd" 2>&1) || out="rc $?"
expect "tmux: the counts" '[[ $out == "⚑4 ✓1" ]]'
uninstalled
out=$(sh -c "$hash_cmd" 2>&1) || true
expect "tmux: nothing when gh-pr-review is not installed" '[[ -z $out ]]'

expect "no gh call" '[[ ! -e $t/gh.log ]]'
finished=true
exit "$fail"
