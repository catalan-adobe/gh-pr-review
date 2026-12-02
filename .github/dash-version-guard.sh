#!/usr/bin/env bash
# CI's check that a PR which changes the dashboard's build also changes its version: a merge to main publishes the
# release dash-v<version> (.github/workflows/dash-release.yml) only when no release has that version, and
# `gh pr-review dash` installs the release of the version in dash/Cargo.toml. A change to dash/src, dash/Cargo.lock
# or dash/Cargo.toml (other than [package]'s version line) needs a version other than the base's; dash/README.md and
# dash/tests do not.
# Usage: .github/dash-version-guard.sh <base> <head>   (two revisions of the repository in the current folder; on a
# pull_request, CI passes the merge commit's first parent, the base branch, and the merge commit)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
source "$root/lib/dash.sh"
[[ $# -eq 2 ]] || {
	echo "Usage: $0 <base> <head>" >&2
	exit 2
}
base=$1 head=$2

# dash/Cargo.toml at a revision, without [package]'s version line (nothing when the revision has none).
toml_without_version() { # <revision>
	local line section=""
	git show "$1:dash/Cargo.toml" 2>/dev/null | while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^[[:space:]]*\[+([^]]*)\]+ ]]; then
			section="${BASH_REMATCH[1]}"
		elif [[ "$section" == package && "$line" =~ ^[[:space:]]*version[[:space:]]*= ]]; then
			continue
		fi
		printf '%s\n' "$line"
	done
}

changed=$(git diff --name-only "$base" "$head" -- dash/src dash/Cargo.lock)
if [[ "$(toml_without_version "$base")" != "$(toml_without_version "$head")" ]]; then
	changed="${changed:+$changed$'\n'}dash/Cargo.toml"
fi
if [[ -z "$changed" ]]; then
	echo "The dashboard's build is unchanged: no version bump needed."
	exit 0
fi
if ! git cat-file -e "$base:dash/Cargo.toml" 2>/dev/null || ! git cat-file -e "$head:dash/Cargo.toml" 2>/dev/null; then
	echo "dash/Cargo.toml is new or removed: no version to compare."
	exit 0
fi
base_version=$(git show "$base:dash/Cargo.toml" | dash_cargo_version) || base_version=""
head_version=$(git show "$head:dash/Cargo.toml" | dash_cargo_version) || {
	echo "Error: dash/Cargo.toml has no [package] version." >&2
	exit 1
}
if [[ "$head_version" == "$base_version" ]]; then
	echo "Error: this change touches the dashboard's build but keeps its version, $head_version:" >&2
	printf '%s\n' "$changed" | sed 's/^/  /' >&2
	echo "Bump version in dash/Cargo.toml (then run cargo check in dash/ to update Cargo.lock): the merge publishes" >&2
	echo "the release dash-v<version>, which gh pr-review dash installs. Without a bump, users keep the old build." >&2
	exit 1
fi
echo "The dashboard's version changes: ${base_version:-none} -> $head_version (the merge publishes dash-v$head_version)."
