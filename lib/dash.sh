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
