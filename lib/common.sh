#!/usr/bin/env bash
# Helpers shared by the review run and the subcommands. Functions only.

# A host as gh takes it, for --hostname, --repo and GH_HOST: as host_key (lib/clones.sh) gives it, lowercase and
# without https's default port, since gh refuses a --hostname with a port (GHE.example.com:443). Another port stays,
# for gh to refuse and say so; a host host_key can't read stays as given, for gh to report.
gh_api_host() { # <host>
	host_key "$1" || printf '%s\n' "$1"
}

# The host of the URL git fetches from: as given, but without https's default port. Git asks its credential helper
# (gh auth git-credential, GIT_AUTH) for the host as the URL spells it, port included, and gh has no login for
# GHE.example.com:443; it finds ghe.example.com's for GHE.example.com, so capitals stay. Another port stays as given.
git_url_host() { # <host>
	printf '%s\n' "${1%:443}"
}

# Sets GH_HOST_NAME, GH_API_HOST, OWNER, REPO and PR_NUM from a PR URL, or from a bare number inside a repo clone.
# GH_HOST_NAME is the host as given, for git (the URL it fetches from, as git_url_host gives it) and the links the tool
# prints; GH_API_HOST is the same host as gh takes it (gh_api_host), for every gh call.
# shellcheck disable=SC2034 # the globals are the result, read by the caller
resolve_target() { # <URL | number>
	local target="$1" repo_json
	if [[ "$target" =~ ^[0-9]+$ ]]; then
		# GH_HOST, when set, names the clone's host for gh: as gh takes it too.
		repo_json=$(
			[[ -z "${GH_HOST:-}" ]] || GH_HOST=$(gh_api_host "$GH_HOST")
			gh repo view --json owner,name,url 2>/dev/null
		) || {
			echo "Error: a bare PR number only works inside a repo clone." >&2
			echo "cd into the repository, or pass the full PR URL." >&2
			exit 1
		}
		OWNER=$(jq -r '.owner.login' <<<"$repo_json")
		REPO=$(jq -r '.name' <<<"$repo_json")
		PR_NUM="$target"
		GH_HOST_NAME=$(jq -r '.url | split("/")[2]' <<<"$repo_json")
	elif [[ "$target" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
		GH_HOST_NAME="${BASH_REMATCH[1]}"
		OWNER="${BASH_REMATCH[2]}"
		REPO="${BASH_REMATCH[3]}"
		PR_NUM="${BASH_REMATCH[4]}"
	else
		echo "Error: expected a GitHub PR URL or PR number, got: $target" >&2
		exit 1
	fi
	GH_API_HOST=$(gh_api_host "$GH_HOST_NAME")
}

# Prints the host of a PR URL as gh takes it (gh_api_host), or nothing for a bare PR number: its host is known only once
# gh repo view has read the clone (resolve_target).
url_api_host() { # <URL | number>
	[[ ! "$1" =~ ^https?://([^/]+)/[^/]+/[^/]+/pull/[0-9]+ ]] || gh_api_host "${BASH_REMATCH[1]}"
}

# Uses another logged-in gh account for this run only: an env token, never `gh auth switch`. Without <host>, or with
# github.com, a github.com account (README): gh looks the login up on github.com, not on the host GH_HOST may name (an
# Enterprise host, which uses its own stored login, or one gh refuses, GHE.example.com:443), and its token is GH_TOKEN.
# With another <host> (as gh_api_host gives it: the PR's, for a review run, show, rounds and gc), the login gh has on
# that host, whose token is the one gh reads for it: GH_ENTERPRISE_TOKEN, and GH_TOKEN as well for a GHE.com host
# (*.ghe.com).
use_gh_user() { # <login> (empty: keep the active account) [host]
	local host=${2:-github.com} token
	[[ -z "$1" ]] && return 0
	if [[ "$host" == github.com ]]; then
		GH_TOKEN=$(gh auth token --hostname github.com --user "$1") || {
			echo "Error: no gh login for '$1' — see: gh auth status" >&2
			exit 1
		}
		export GH_TOKEN GITHUB_TOKEN="$GH_TOKEN"
		return 0
	fi
	token=$(gh auth token --hostname "$host" --user "$1") || {
		echo "Error: no gh login for '$1' on $host — see: gh auth status" >&2
		exit 1
	}
	export GH_ENTERPRISE_TOKEN="$token" GITHUB_ENTERPRISE_TOKEN="$token"
	case "$host" in *.ghe.com) export GH_TOKEN="$token" GITHUB_TOKEN="$token" ;; esac
}
