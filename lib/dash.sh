#!/usr/bin/env bash
# The `gh pr-review dash` subcommand: the terminal dashboard (dash/ in this repo). Functions only.

# Runs gh-pr-review-dash from PATH with the arguments as given, in place of this script. It reads its data from this
# script (GH_PR_REVIEW_BIN, unless the caller set one), so the dashboard and the CLI are the same version. Fails (1)
# with how to install it when it is not on PATH.
cmd_dash() { # [gh-pr-review-dash's arguments]
	local bin
	if ! bin=$(command -v gh-pr-review-dash); then
		echo "Error: gh-pr-review-dash is not installed (it is not on PATH). Install it with Rust 1.88 or newer:" >&2
		echo "  cargo install --locked --git https://github.com/catalan-adobe/gh-pr-review gh-pr-review-dash" >&2
		echo "or, from a clone of gh-pr-review: cargo install --locked --path dash" >&2
		return 1
	fi
	GH_PR_REVIEW_BIN=${GH_PR_REVIEW_BIN:-${LIB_DIR%/lib}/gh-pr-review} exec "$bin" "$@"
}

# Prints the [package] version of a Cargo.toml read on stdin (version = "…", the line cargo writes), and fails (1)
# when there is none. A version in another table ([dependencies], a [[bin]]) is not the package's.
dash_cargo_version() { # < Cargo.toml
	local line section=""
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^[[:space:]]*\[+([^]]*)\]+ ]]; then
			section="${BASH_REMATCH[1]}"
		elif [[ "$section" == package && "$line" =~ ^[[:space:]]*version[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
			printf '%s\n' "${BASH_REMATCH[1]}"
			return 0
		fi
	done
	return 1
}
