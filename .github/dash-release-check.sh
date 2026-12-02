#!/usr/bin/env bash
# The release workflow's check (.github/workflows/dash-release.yml): is dash-v<version> to be built at <commit>? It
# prints build=true when the tag does not exist (in this clone: the workflow's checkout fetches every tag), build=false
# when it exists at a commit with the same dashboard build inputs (dash-inputs.sh) as <commit>, and fails (1) when
# that commit's inputs differ: two PRs that bumped to the same version and both merged, the second one's change would
# otherwise never be released while users get a binary that reports its version. Messages on stderr; build=… on stdout
# (for $GITHUB_OUTPUT).
# Usage: .github/dash-release-check.sh <version> <commit>   (in the repository's clone)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
source "$root/.github/dash-inputs.sh"
[[ $# -eq 2 ]] || {
	echo "Usage: $0 <version> <commit>" >&2
	exit 2
}
tag="dash-v$1" commit=$2

if ! tagged=$(git rev-parse -q --verify "refs/tags/$tag^{commit}"); then
	echo "$tag does not exist yet: building it." >&2
	echo "build=true"
	exit 0
fi
changed=$(dash_input_changes "$tagged" "$commit")
if [[ -n "$changed" ]]; then
	echo "Error: $tag exists but was built from different sources: bump dash/Cargo.toml." >&2
	echo "The tag is at $tagged; this commit, $commit, changes the dashboard's build since:" >&2
	printf '%s\n' "$changed" | sed 's/^/  /' >&2
	echo "Two changes likely bumped to the same version. Bump version in dash/Cargo.toml (then run cargo check in" >&2
	echo "dash/ to update Cargo.lock) in a new PR: its merge publishes the release of that version." >&2
	exit 1
fi
echo "$tag exists, built from the same sources ($tagged): nothing to release." >&2
echo "build=false"
