#!/usr/bin/env bash
# The dashboard's build inputs, for CI's version check (dash-version-guard.sh) and the release's
# (dash-release-check.sh): dash/src, dash/Cargo.lock and dash/Cargo.toml other than [package]'s version line.
# dash/README.md and dash/tests are not. Functions only; they run git in the current folder.

# dash/Cargo.toml at a revision, without [package]'s version line (nothing when the revision has none).
dash_toml_without_version() { # <revision>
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

# The build inputs that differ between two revisions, one path a line (nothing when none does): the files of dash/src
# and dash/Cargo.lock, and dash/Cargo.toml when it differs other than by its version.
dash_input_changes() { # <revision> <revision>
	local changed
	changed=$(git diff --name-only "$1" "$2" -- dash/src dash/Cargo.lock) || return 1
	if [[ "$(dash_toml_without_version "$1")" != "$(dash_toml_without_version "$2")" ]]; then
		changed="${changed:+$changed$'\n'}dash/Cargo.toml"
	fi
	[[ -z "$changed" ]] || printf '%s\n' "$changed"
}
