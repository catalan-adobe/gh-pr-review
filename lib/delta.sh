#!/usr/bin/env bash
# What changed since the last round: how to show it (pick_delta) and which files it touched (changed_files).
# Functions only. Git runs quietly in the review checkout: stdout carries the JSON or the paths, nothing else.
# Uses rgit and rgit_net (lib/clones.sh).

# Prints `{mode, reason, commands, prev_head, prev_base, head, base}` as one compact JSON line. Modes:
#   incremental  the previous head is an ancestor of the head: `git diff --stat` and `git diff` from it. When the
#                author merged the base branch in since, the diff starts from the previous head merged onto the new
#                base (a tree, in the extra field `from`), so what the base brought is left out.
#   rebased      the previous head is not an ancestor (rebase or force-push): a `git range-diff` of the two ranges.
#   full         anything else, with a short human reason: a base merge with conflicts, a base that is not a
#                descendant of the previous base (the PR was retargeted), or a previous base that is unknown (a round
#                read back from its Markdown has none): what the last round reviewed can't be established, so a
#                retarget can't be ruled out. The round then reviews the whole PR.
# The previous head and base come from a marker on the PR, which anyone can edit: they count only as full object IDs
# (40 or 64 hex digits), checked before git sees them. A name (HEAD, main), a short SHA or an option is `full`.
# The four SHA fields are full SHAs when the checkout has the commit, else as given ("" when unknown); changed_files
# reads them. Never fails: every git error ends in `full`.
pick_delta() { # <repo-dir> <prev-head> <prev-base> <head> <base>
	local repo=$1 prev_head=$2 prev_base=$3 head=$4 base=$5 sha old new reason tree
	if [[ -z "$prev_head" ]]; then
		delta_json full "no previous round" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if ! delta_object_id "$prev_head"; then
		delta_json full "previous head is not a full commit ID" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if [[ -z "$prev_base" ]]; then
		delta_json full "the previous round's base is unknown" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if ! delta_object_id "$prev_base"; then
		delta_json full "previous base is not a full commit ID" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if sha=$(delta_resolve "$repo" "$head"); then head=$sha; else
		delta_json full "head ${head:0:12} not in the checkout" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if sha=$(delta_find "$repo" "$prev_head"); then prev_head=$sha; else
		delta_json full "previous head ${prev_head:0:12} not found after fetch" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	delta_connect "$repo" "$prev_head" "$head"

	# The PR's base moved backward or sideways (it was retargeted, say from a parent branch to main): commits that were
	# base last round are in the PR now, and no diff of the PR's own commits shows them. Only the whole PR does.
	if sha=$(delta_find "$repo" "$prev_base"); then prev_base=$sha; else
		delta_json full "previous base ${prev_base:0:12} not found after fetch" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	if sha=$(delta_resolve "$repo" "$base"); then base=$sha; else
		delta_json full "base ${base:0:12} not in the checkout" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi
	delta_connect "$repo" "$prev_base" "$base"
	if ! rgit -C "$repo" merge-base --is-ancestor "$prev_base" "$base" >/dev/null 2>&1; then
		delta_json full "the PR's base changed" "$prev_head" "$prev_base" "$head" "$base"
		return 0
	fi

	if rgit -C "$repo" merge-base --is-ancestor "$prev_head" "$head" >/dev/null 2>&1; then
		# The author merged the base branch in since: a plain diff would show everything the base brought. Compare with
		# the previous head merged onto the new base instead, which leaves the author's own changes.
		if sha=$(delta_resolve "$repo" "$base") &&
			! rgit -C "$repo" merge-base --is-ancestor "$sha" "$prev_head" >/dev/null 2>&1; then
			if tree=$(rgit -C "$repo" merge-tree --write-tree "$prev_head" "$sha" 2>/dev/null); then
				tree=${tree%%$'\n'*}
				delta_json incremental "the base branch was merged in: compared with the previous head merged onto the new base" \
					"$prev_head" "$prev_base" "$head" "$sha" "git diff --stat ${tree} ${head}" "git diff ${tree} ${head}" |
					jq -c --arg from "$tree" '. + {from: $from}'
				return 0
			fi
			# A merge with conflicts: the author's resolution lives in the merge commit, which range-diff skips. Only
			# the whole PR shows it.
			delta_json full "the base branch was merged in with conflicts" "$prev_head" "$prev_base" "$head" "$sha"
			return 0
		else
			reason="previous head is an ancestor of the head"
			[[ "$prev_head" != "$head" ]] || reason="no new commits since the previous round"
			delta_json incremental "$reason" "$prev_head" "$prev_base" "$head" "$base" \
				"git diff --stat ${prev_head}..${head}" "git diff ${prev_head}..${head}"
			return 0
		fi
	fi

	# Rebase or force-push: a plain diff would mix in what the base branch did, so compare the two ranges instead.
	old="${prev_base}..${prev_head}"
	new="${base}..${head}"
	# Try it before handing it to the reviewer: a range it cannot walk (shallow history, odd ranges) fails here.
	if rgit -C "$repo" range-diff --no-color "$old" "$new" >/dev/null 2>&1; then
		delta_json rebased "previous head is not an ancestor of the head (rebase or force-push)" \
			"$prev_head" "$prev_base" "$head" "$base" "git range-diff $old $new"
	else
		reason="range-diff failed on ${prev_base:0:12}..${prev_head:0:12} ${base:0:12}..${head:0:12}"
		delta_json full "$reason" "$prev_head" "$prev_base" "$head" "$base"
	fi
	return 0
}

# Prints the paths the delta touched, one per line, sorted and unique: the code that counts as "touched".
#   incremental  the files changed between the previous head (or `from`) and the head.
#   rebased      the files whose change in the PR differs between the old and the new version, plus the files the
#                PR newly touches or no longer touches. A file the base did not change compares its old and new
#                content. A file the base changed between the previous base and the new one is always listed: the
#                PR's edit can move inside it in ways no comparison of the two patches can tell from the base's own
#                changes, so it counts as touched.
#   full         nothing.
# Fails when git cannot list or compare the files: an unknown scope is not an empty one.
changed_files() { # <repo-dir> <delta-json>
	local repo=$1 mode prev_head prev_base head base from path old new names
	{
		IFS= read -r mode
		IFS= read -r prev_head
		IFS= read -r prev_base
		IFS= read -r head
		IFS= read -r base
		IFS= read -r from
	} < <(jq -r '.mode, .prev_head // "", .prev_base // "", .head // "", .base // "", .from // ""' <<<"$2")
	case "$mode" in
	incremental)
		# from: the previous head merged onto the new base, when the author merged the base in.
		names=$(delta_names "$repo" "${from:-$prev_head}" "$head") || return 1
		[[ -z "$names" ]] || LC_ALL=C sort -u <<<"$names"
		;;
	rebased)
		names=$(delta_names "$repo" "$base" "$head") || return 1
		old=$(delta_names "$repo" "$prev_base" "$prev_head") || return 1
		names=$(printf '%s\n%s\n' "$names" "$old" | LC_ALL=C sort -u)
		while IFS= read -r path; do
			[[ -n "$path" ]] || continue
			old=$(delta_blob "$repo" "$prev_base" "$path") || return 1
			new=$(delta_blob "$repo" "$base" "$path") || return 1
			if [[ "$old" == "$new" ]]; then
				# The base did not touch the file: the two versions of the PR's file say it all, where a moved hunk counts.
				old=$(delta_blob "$repo" "$prev_head" "$path") || return 1
				new=$(delta_blob "$repo" "$head" "$path") || return 1
			fi
			[[ "$old" == "$new" ]] || printf '%s\n' "$path"
		done <<<"$names"
		;;
	full) ;;
	*) return 1 ;;
	esac
}

# Prints the lines the PR adds or changes, as one compact JSON object: each path the diff from <base> to <head> touches,
# with the ranges of its new lines, [[first, last], ...] (head-side line numbers). A path with no such line (a removal
# only, a binary file, a mode change) gets [[1, 2147483647]]: the whole file counts as changed, since its lines cannot
# be told apart. No renames: a moved file is new, all of it. Fails when git does, or when a path comes quoted (a
# control character, a quote or a backslash in it): an unknown scope is not an empty one.
changed_lines() { # <repo-dir> <base> <head>
	local names hunks
	names=$(delta_names "$1" "$2" "$3") || return 1
	hunks=$(
		set -o pipefail
		rgit -C "$1" -c core.quotePath=false diff --no-color --no-ext-diff --no-textconv --no-renames -U0 "$2" "$3" |
			awk -v OFS='\t' '
				/^\+\+\+ "/ { bad = 1; exit }
				/^\+\+\+ \/dev\/null$/ { path = ""; next }
				# git ends the name with a tab when it holds a space; a name with a tab of its own comes quoted.
				/^\+\+\+ b\// { path = substr($0, 7); sub(/\t$/, "", path); next }
				/^@@ / && path != "" {
					split($3, n, ",")
					start = substr(n[1], 2) + 0
					count = (2 in n) ? n[2] + 0 : 1
					if (count > 0) print path, start, start + count - 1
				}
				END { if (bad) exit 1 }'
	) || return 1
	jq -cn --arg names "$names" --arg hunks "$hunks" '
		($hunks | split("\n") | map(select(. != "") | split("\t") | {p: .[0], r: [(.[1] | tonumber), (.[2] | tonumber)]})
			| group_by(.p) | map({key: .[0].p, value: map(.r)}) | from_entries) as $ranges
		| $names | split("\n") | map(select(. != "")) | unique
		| map({key: ., value: ($ranges[.] // [[1, 2147483647]])}) | from_entries'
}

# ── helpers ──────────────────────────────────────────────────────────────────

delta_json() { # <mode> <reason> <prev-head> <prev-base> <head> <base> [command...]
	jq -cn --arg mode "$1" --arg reason "$2" --arg prev_head "$3" --arg prev_base "$4" --arg head "$5" \
		--arg base "$6" '{mode: $mode, reason: $reason, commands: $ARGS.positional,
		prev_head: $prev_head, prev_base: $prev_base, head: $head, base: $base}' --args "${@:7}"
}

# A full hexadecimal object ID: 40 digits (SHA-1) or 64 (SHA-256).
delta_object_id() { # <value>
	[[ "$1" =~ ^[0-9a-f]{40}$ || "$1" =~ ^[0-9a-f]{64}$ ]]
}

# Prints the full SHA of a commit the checkout has. Fails when it is missing (or the SHA is empty).
delta_resolve() { # <repo-dir> <sha>
	[[ -n "$2" ]] || return 1
	rgit -C "$1" rev-parse --verify --quiet --end-of-options "${2}^{commit}" 2>/dev/null
}

# Like delta_resolve, but a missing commit gets one fetch by SHA first. GitHub serves commits that are still in the
# repository (refs/pull/* keeps many alive), so a commit older than the clone's depth usually comes back.
delta_find() { # <repo-dir> <sha>
	delta_resolve "$1" "$2" && return 0
	local depth=()
	# --depth only in a shallow clone: in a full one it would cut the history short.
	if delta_shallow "$1"; then depth=(--depth 50); fi
	# Same credentials as the clone (rgit_net: GIT_AUTH, when the script set it), no hooks, no automatic maintenance (it
	# can prune the clone's other worktrees), quiet; errors only mean "missing".
	# From DELTA_REMOTE, the PR's repository (in a local clone, origin may be a fork), and no FETCH_HEAD in the clone.
	rgit_net -C "$1" fetch --quiet --no-tags \
		--no-auto-maintenance --no-write-fetch-head ${depth[@]+"${depth[@]}"} --end-of-options "${DELTA_REMOTE:-origin}" "$2" >/dev/null 2>&1 || true
	delta_resolve "$1" "$2"
}

# In a shallow clone the previous head can be an ancestor of the head yet sit below the head's shallow boundary:
# the histories then share no commit and --is-ancestor says no. Deepen the head's history once, so the check can
# see the link. Connected histories, or a full clone, need nothing.
delta_connect() { # <repo-dir> <prev-head> <head>
	delta_shallow "$1" || return 0
	rgit -C "$1" merge-base "$2" "$3" >/dev/null 2>&1 && return 0
	rgit_net -C "$1" fetch --quiet --no-tags \
		--no-auto-maintenance --no-write-fetch-head --deepen 50 --end-of-options "${DELTA_REMOTE:-origin}" "$3" >/dev/null 2>&1 || true
}

# The paths changed between two commits, one per line. Fails when git does.
delta_names() { # <repo-dir> <from> <to>
	(
		set -o pipefail
		rgit -C "$1" diff --name-only --no-renames -z "$2" "$3" | tr '\0' '\n'
	)
}

delta_shallow() { # <repo-dir>
	[[ "$(rgit -C "$1" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]
}

# A file's mode, type and blob ID in a commit, or nothing when the commit does not have it. Fails when git does.
delta_blob() { # <repo-dir> <commit> <path>
	(
		set -o pipefail
		rgit --literal-pathspecs -C "$1" ls-tree -z --full-tree "$2" -- "$3" | tr '\0' '\n' | awk -F '\t' 'NR == 1 { print $1 }'
	)
}

# ── the delta subcommand ─────────────────────────────────────────────────────

# The `gh pr-review delta <PR-URL> [--color]` subcommand: what changed on the PR since its last round, as git shows it
# (the dashboard's `d` pages it). It only reads, and only on this machine: the PR's clone, which its pr.json names, and
# the refs the runs keep there. The last round is the highest K with a <pr_refs>/round-<K> ref (the last round posted
# from this machine), the head <pr_refs>/head, as the last round or preview fetched it: nothing is fetched, so commits
# pushed since are not in it. pick_delta picks how to show it (a diff, or a range-diff after a rebase) with its network
# off (rgit_net fails), and git writes nothing into the clone: the tree a merged-in base needs goes to a temporary object
# folder, and no comparison uses the clone's diff drivers (delta_no_drivers), whose cache would write a ref there.
# A delta it can't narrow to the PR's own changes (full) is a plain diff of the two heads, and says so.
# --color colors git's output. Fails (1) with a message when there is no clone, no round ref or no head ref.
cmd_delta() { # <PR-URL> [--color]
	local target="" color=() usage host key refs clone ref k="" n head prev_head prev_base base
	usage="Usage: gh pr-review delta <PR-URL> [--color]"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--color)
			color=(--color=always)
			shift
			;;
		-h | --help)
			echo "$usage"
			echo "What changed on the PR since its last round posted from this machine, from the refs its clone keeps."
			echo "Reads only: no fetch, no GitHub call (the head is the one the last round or preview fetched)."
			return 0
			;;
		-*)
			echo "Unknown option for delta: $1" >&2
			return 1
			;;
		*)
			[[ -z "$target" ]] || {
				echo "Extra argument: $1" >&2
				return 1
			}
			target="$1"
			shift
			;;
		esac
	done
	# A URL only: a bare number needs GitHub (gh repo view) to name the repository.
	if [[ ! "$target" =~ ^https?://[^/]+/[^/]+/[^/]+/pull/[0-9]+ ]]; then
		echo "$usage" >&2
		return 1
	fi
	resolve_target "$target"
	host=$(host_key "$GH_HOST_NAME") || {
		echo "Error: not a usable host: $GH_HOST_NAME" >&2
		return 1
	}
	# OWNER, REPO and PR_NUM are resolve_target's; PR_STATE_DIR is pr_json_get's.
	# shellcheck disable=SC2153,SC2034
	key=$(pr_key "$host" "$OWNER" "$REPO" "$PR_NUM") && refs=$(pr_refs "$key") &&
		PR_STATE_DIR=$(pr_state_dir "$host" "$OWNER" "$REPO" "$PR_NUM") && clone=$(pr_json_get clone) || return 1
	if [[ -z "$clone" || ! -d "$clone" ]]; then
		echo "Error: no clone of $OWNER/$REPO#$PR_NUM here (no round or preview of it ran on this machine, or gc" \
			"removed it): nothing to compare" >&2
		return 1
	fi
	while IFS= read -r ref; do
		n=${ref#"$refs/round-"}
		[[ "$ref" == "$refs/round-$n" && "$n" =~ ^[0-9]+$ ]] || continue
		[[ -n "$k" && "$((10#$n))" -le "$((10#$k))" ]] || k=$n
	done < <(rgit -C "$clone" for-each-ref --format='%(refname)' "$refs/" 2>/dev/null)
	if [[ -z "$k" ]]; then
		echo "Error: no round of $OWNER/$REPO#$PR_NUM was posted from this machine (no $refs/round-<K> in $clone):" \
			"nothing to compare with" >&2
		return 1
	fi
	if ! head=$(rgit -C "$clone" rev-parse --verify --quiet "$refs/head^{commit}") ||
		! prev_head=$(rgit -C "$clone" rev-parse --verify --quiet "$refs/round-$k^{commit}"); then
		echo "Error: the refs of $OWNER/$REPO#$PR_NUM in $clone can't be read" >&2
		return 1
	fi
	prev_base=$(rgit -C "$clone" rev-parse --verify --quiet "$refs/round-$k-base^{commit}") || prev_base=""
	base=$(rgit -C "$clone" merge-base "$head" "$refs/base" 2>/dev/null) || base=""
	echo "Delta of $OWNER/$REPO#$PR_NUM since round $k: ${prev_head:0:12} -> ${head:0:12}"
	echo "The head is the one the last round or preview fetched; a new one fetches the newest."
	if [[ "$prev_head" == "$head" ]]; then
		echo "No new commits since round $k."
		return 0
	fi
	(
		# Reads only: no fetch (rgit_net fails), and the objects git makes (merge-tree's) go to a folder of their own.
		rgit_net() { return 1; }
		objects=$(mktemp -d) || exit 1
		trap 'rm -rf "$objects"' EXIT
		common=$(cd "$clone" && cd "$(rgit rev-parse --git-common-dir)" && pwd -P) || exit 1
		export GIT_OBJECT_DIRECTORY="$objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$common/objects"
		delta_no_drivers "$clone"
		delta=$(pick_delta "$clone" "$prev_head" "$prev_base" "$head" "$base") || exit 1
		if [[ "$(jq -r .mode <<<"$delta")" == full ]]; then
			echo "A plain diff of the two heads: what the base brought is in it too ($(jq -r .reason <<<"$delta"))."
			commands=("git diff --stat $prev_head $head" "git diff $prev_head $head")
		else
			echo "$(jq -r '.mode + ": " + .reason' <<<"$delta")."
			commands=()
			while IFS= read -r line; do commands+=("$line"); done < <(jq -r '.commands[]' <<<"$delta")
		fi
		for line in "${commands[@]}"; do
			echo ""
			# Each command is git, a subcommand and options or object IDs: no spaces inside a word. A diff converts
			# no text and runs no external diff (delta_no_drivers says why).
			read -r -a words <<<"$line"
			drivers=()
			[[ "${words[1]}" != diff ]] || drivers=(--no-textconv --no-ext-diff)
			rgit -C "$clone" "${words[1]}" ${drivers[@]+"${drivers[@]}"} ${color[@]+"${color[@]}"} "${words[@]:2}" ||
				exit 1
		done
	)
}

# Turns the text conversions of the clone <repo>'s diff drivers off for every git command this shell runs from now on.
# A driver with a text conversion (diff.<driver>.textconv) and its cache (cachetextconv) would write
# refs/notes/textconv/<driver> into the clone, its commit in the temporary object folder that is gone after: a broken
# ref. `git diff --no-textconv --no-ext-diff` (cmd_delta's diffs) uses no driver, but the `git log -p` range-diff runs
# (its check in pick_delta, and the one cmd_delta prints) takes no such option: every driver the config defines, at any
# level, gets cachetextconv=false and `cat` as its conversion (the text as it is), in git's environment config
# (GIT_CONFIG_COUNT, after the pairs already there), which the config files can't override and range-diff passes on to
# its `git log`. External diff drivers run in `git diff` only, and merge-tree uses no diff driver. Config a parent git
# passed on (GIT_CONFIG_PARAMETERS, from its `-c`) outranks GIT_CONFIG_COUNT, so it is dropped first, as the reviewer's
# git drops it (lib/guard.sh): a driver it named is then gone, and one in the config files gets the pairs.
delta_no_drivers() { # <repo>
	unset GIT_CONFIG_PARAMETERS
	local n=${GIT_CONFIG_COUNT:-0} name driver
	[[ "$n" =~ ^[0-9]+$ ]] || n=0
	while IFS= read -r -d '' name; do
		driver=${name#diff.}
		driver=${driver%.*}
		export "GIT_CONFIG_KEY_$n=diff.$driver.cachetextconv" "GIT_CONFIG_VALUE_$n=false"
		n=$((n + 1))
		export "GIT_CONFIG_KEY_$n=diff.$driver.textconv" "GIT_CONFIG_VALUE_$n=cat"
		n=$((n + 1))
	done < <(rgit -C "$1" config -z --name-only --get-regexp '^diff\..*\.(textconv|cachetextconv)$' 2>/dev/null || true)
	export GIT_CONFIG_COUNT=$n
}
