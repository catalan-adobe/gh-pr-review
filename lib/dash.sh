#!/usr/bin/env bash
# The `gh pr-review dash` subcommand: the terminal dashboard (dash/ in this repo). Functions only.

# The dashboard: gh-pr-review-dash, built from dash/ in this repo. `gh pr-review dash` runs the one of the version in
# this checkout's dash/Cargo.toml (the version a release has: dash-release.yml publishes dash-v<version>), installing
# or updating it first when the one it finds is of another version.
DASH_DEFAULT_REPO=catalan-adobe/gh-pr-review

# Runs the dashboard with the arguments as given, in place of this script. It reads its data from this script
# (GH_PR_REVIEW_BIN, unless the caller set one), so the dashboard and the CLI are the same version. The binary is
# GH_PR_REVIEW_DASH when set (as is, for development), else the managed one (dash_managed_bin), else gh-pr-review-dash
# on PATH. When it is not of the version this checkout needs, or there is none, it installs that version (dash_install)
# first, saying so in one line, and starts it: a PATH binary of another version stays as it is, the managed one is
# installed beside it. When that fails, it starts the binary it had, with a warning, or fails (1) without one.
# --install [--from-source] installs (dash_install) and starts nothing.
cmd_dash() { # [--install [--from-source] | gh-pr-review-dash's arguments]
	local arg install=false from_source=false want bin have managed line
	for arg in "$@"; do
		case "$arg" in
		--install) install=true ;;
		--from-source) from_source=true ;;
		esac
	done
	if [[ "$install" == true || "$from_source" == true ]]; then
		for arg in "$@"; do
			[[ "$arg" == --install || "$arg" == --from-source ]] || {
				echo "Error: dash --install takes --from-source only, not $arg" >&2
				return 1
			}
		done
		[[ "$install" == true ]] || {
			echo "Error: --from-source goes with --install: gh pr-review dash --install --from-source" >&2
			return 1
		}
		dash_install "$from_source"
		return
	fi
	if [[ -n "${GH_PR_REVIEW_DASH:-}" ]]; then
		[[ -f "$GH_PR_REVIEW_DASH" && -x "$GH_PR_REVIEW_DASH" ]] || {
			echo "Error: GH_PR_REVIEW_DASH is not an executable file: $GH_PR_REVIEW_DASH" >&2
			return 1
		}
		dash_exec "$GH_PR_REVIEW_DASH" "$@"
	fi
	managed=$(dash_managed_bin)
	bin=""
	if [[ -f "$managed" && -x "$managed" ]]; then
		bin=$managed
	else
		bin=$(command -v gh-pr-review-dash) || bin=""
	fi
	# Without dash/Cargo.toml in this checkout there is no version to match, and nothing to build: the binary found.
	if ! want=$(dash_required_version); then
		[[ -n "$bin" ]] && dash_exec "$bin" "$@"
		echo "Error: gh-pr-review-dash is not installed (not in $(dirname "$managed") or on PATH)." >&2
		echo "Install it with Rust 1.88 or newer:" >&2
		echo "  cargo install --locked --git https://github.com/$DASH_DEFAULT_REPO gh-pr-review-dash" >&2
		return 1
	fi
	have=""
	[[ -z "$bin" ]] || have=$(dash_bin_version "$bin") || have=""
	[[ "$have" == "$want" ]] && dash_exec "$bin" "$@"
	if [[ -z "$bin" ]]; then
		echo "The dashboard is missing; installing ${want}…" >&2
	elif [[ "$bin" != "$managed" ]]; then
		line="The dashboard on PATH ($bin) is ${have:-of an unknown version}; installing $want in"
		echo "$line $(dirname "$managed") (the one on PATH stays)…" >&2
	else
		echo "The dashboard is ${have:-of an unknown version}; installing ${want}…" >&2
	fi
	if dash_install false; then
		dash_exec "$managed" "$@"
	fi
	[[ -n "$bin" ]] || return 1
	line="Warning: the dashboard could not be updated to $want (above); starting $bin (${have:-unknown version})."
	echo "$line Retry: gh pr-review dash --install" >&2
	dash_exec "$bin" "$@"
}

# Prints the dashboard's binary for a command that runs it for one task and goes on (config-edit: gh pr-review hold,
# unhold and lane), rather than starting the dashboard: GH_PR_REVIEW_DASH when set (as is, as cmd_dash takes it), else
# the managed binary or gh-pr-review-dash on PATH when it is of this checkout's version, else the managed one, installed
# first (dash_install, its steps on stderr, after a line that says why). A binary of another version may not know the
# task, so it is not used; without dash/Cargo.toml in this checkout (no version to match), the one found. Fails (1),
# saying why, when there is none.
dash_tool_bin() {
	local managed want bin have
	if [[ -n "${GH_PR_REVIEW_DASH:-}" ]]; then
		[[ -f "$GH_PR_REVIEW_DASH" && -x "$GH_PR_REVIEW_DASH" ]] || {
			echo "Error: GH_PR_REVIEW_DASH is not an executable file: $GH_PR_REVIEW_DASH" >&2
			return 1
		}
		printf '%s\n' "$GH_PR_REVIEW_DASH"
		return 0
	fi
	managed=$(dash_managed_bin)
	if ! want=$(dash_required_version); then
		for bin in "$managed" "$(command -v gh-pr-review-dash || true)"; do
			[[ -n "$bin" && -f "$bin" && -x "$bin" ]] && printf '%s\n' "$bin" && return 0
		done
		echo "Error: gh-pr-review-dash is not installed (not in $(dirname "$managed") or on PATH)." >&2
		return 1
	fi
	for bin in "$managed" "$(command -v gh-pr-review-dash || true)"; do
		[[ -n "$bin" && -f "$bin" && -x "$bin" ]] || continue
		have=$(dash_bin_version "$bin") || continue
		[[ "$have" != "$want" ]] || {
			printf '%s\n' "$bin"
			return 0
		}
	done
	echo "This edit is made by the dashboard's binary, which is missing or of another version; installing ${want}…" >&2
	dash_install false >&2 || return 1
	printf '%s\n' "$managed"
}

# Runs <bin> in place of this script, with GH_PR_REVIEW_BIN set to this script unless the caller set one.
dash_exec() { # <bin> [args...]
	local bin=$1
	shift
	GH_PR_REVIEW_BIN=${GH_PR_REVIEW_BIN:-${LIB_DIR%/lib}/gh-pr-review} exec "$bin" "$@"
}

# The managed binary's path, where dash_install puts it (it may not be there): in $XDG_DATA_HOME, else ~/.local/share.
# A relative XDG_DATA_HOME is invalid (XDG Base Directory spec), so ignored, as state_root does for XDG_STATE_HOME.
dash_managed_bin() {
	local xdg="${XDG_DATA_HOME:-}"
	[[ "$xdg" == /* ]] || xdg="$HOME/.local/share"
	printf '%s\n' "$xdg/gh-pr-review/bin/gh-pr-review-dash"
}

# The version this checkout needs: dash/Cargo.toml's. Fails (1) when the checkout has none.
dash_required_version() {
	local toml="${LIB_DIR%/lib}/dash/Cargo.toml"
	[[ -f "$toml" ]] && dash_cargo_version <"$toml"
}

# The version a gh-pr-review-dash prints for --version (gh-pr-review-dash <version>), or fails (1). It runs <bin>.
dash_bin_version() { # <bin>
	local line
	line=$("$1" --version 2>/dev/null </dev/null | head -n 1) || true
	[[ "$line" =~ ^gh-pr-review-dash[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]] || return 1
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# The Rust target of a release archive for this machine (uname), or fails (1) for one the releases have no binary for.
dash_target() {
	case "$(uname -s)/$(uname -m)" in
	Darwin/arm64 | Darwin/aarch64) echo aarch64-apple-darwin ;;
	Darwin/x86_64) echo x86_64-apple-darwin ;;
	Linux/x86_64 | Linux/amd64) echo x86_64-unknown-linux-musl ;;
	Linux/aarch64 | Linux/arm64) echo aarch64-unknown-linux-musl ;;
	*) return 1 ;;
	esac
}

# owner/repo of this checkout's origin when it is on github.com (https, ssh or scp-like, with or without .git), the
# repo whose releases match its version; else the upstream repo.
dash_release_repo() {
	local url key
	url=$(git -C "${LIB_DIR%/lib}" config --get remote.origin.url 2>/dev/null) || url=""
	key=$(normalize_remote "$url" 2>/dev/null) || key=""
	if [[ "$key" == github.com/*/* ]]; then
		printf '%s\n' "${key#github.com/}"
	else
		printf '%s\n' "$DASH_DEFAULT_REPO"
	fi
}

# The SHA-256 of a file, in lowercase hex, with shasum (macOS) or sha256sum (Linux).
dash_sha256() { # <file>
	local sum
	if command -v shasum >/dev/null; then
		sum=$(shasum -a 256 "$1") || return 1
	elif command -v sha256sum >/dev/null; then
		sum=$(sha256sum "$1") || return 1
	else
		return 1
	fi
	tr '[:upper:]' '[:lower:]' <<<"${sum%% *}"
}

# Installs the dashboard of the version this checkout needs as the managed binary (dash_managed_bin): the release's
# prebuilt binary for this machine, else (no release of that version yet, no binary for this machine, a failed download
# or check) a build of this checkout's dash/ with cargo. <from_source> true skips the release. Nothing it downloads
# runs before its checksum matches the release's SHA256SUMS, and what it installs must print the version for
# --version, run as a temporary file beside the managed binary (dash_stage); it replaces the managed binary in one
# rename. It prints each step on stderr, and fails (1) saying what failed and the ways out.
dash_install() { # <from_source: true|false>
	local tmp rc=0
	# Absolute (a relative TMPDIR gives a relative one): cargo runs in another folder.
	tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || return 1
	dash_install_in "$tmp" "$1" || rc=$?
	rm -rf "$tmp"
	return "$rc"
}

dash_install_in() { # <temporary folder> <from_source>
	local tmp=$1 from_source=$2 want target repo asset expected actual got prebuilt="" cargo_err="" built="" rc
	if ! want=$(dash_required_version); then
		echo "Error: this gh-pr-review has no dash/Cargo.toml (${LIB_DIR%/lib}): no version of the dashboard to install." >&2
		return 1
	fi
	if [[ "$from_source" == true ]]; then
		prebuilt="--from-source"
	elif ! target=$(dash_target); then
		prebuilt="no prebuilt binary for $(uname -s) $(uname -m)"
	elif ! command -v gh >/dev/null; then
		prebuilt="gh is not on PATH"
	else
		repo=$(dash_release_repo)
		asset="gh-pr-review-dash-$want-$target.tar.gz"
		echo "Downloading $asset from the release dash-v$want of ${repo}…" >&2
		mkdir "$tmp/dl" "$tmp/x"
		if ! gh release download "dash-v$want" --repo "github.com/$repo" --pattern "$asset" --pattern SHA256SUMS \
			--dir "$tmp/dl" >/dev/null 2>"$tmp/gh.err"; then
			prebuilt="the download failed ($(tail -n 1 "$tmp/gh.err"))"
		elif [[ ! -f "$tmp/dl/$asset" || ! -f "$tmp/dl/SHA256SUMS" ]]; then
			prebuilt="the release has no $asset or SHA256SUMS"
		else
			expected=$(awk -v f="$asset" '$2 == f || $2 == "*" f { print tolower($1); exit }' "$tmp/dl/SHA256SUMS")
			actual=$(dash_sha256 "$tmp/dl/$asset") || actual=""
			if [[ -z "$expected" ]]; then
				prebuilt="SHA256SUMS has no line for $asset"
			elif [[ -z "$actual" ]]; then
				prebuilt="no shasum or sha256sum to check $asset"
			elif [[ "$actual" != "$expected" ]]; then
				prebuilt="$asset does not match SHA256SUMS (sha256 $actual, expected $expected)"
			else
				echo "Checksum OK ($asset, SHA256SUMS)." >&2
				if ! tar -xzf "$tmp/dl/$asset" -C "$tmp/x" gh-pr-review-dash 2>/dev/null ||
					[[ -L "$tmp/x/gh-pr-review-dash" || ! -f "$tmp/x/gh-pr-review-dash" ]]; then
					prebuilt="$asset has no gh-pr-review-dash file"
				else
					rc=0
					dash_stage "$tmp/x/gh-pr-review-dash" "$want" || rc=$?
					[[ $rc != 2 ]] || return 1
					[[ $rc == 0 ]] || prebuilt="the prebuilt binary is ${got:-of an unknown version}, not $want"
				fi
			fi
		fi
	fi
	if [[ -z "$built" ]]; then
		[[ "$prebuilt" == --from-source ]] || echo "No prebuilt binary: $prebuilt." >&2
		if ! command -v cargo >/dev/null; then
			cargo_err="cargo is not on PATH"
		else
			echo "Building $want from source with cargo (${LIB_DIR%/lib}/dash; a minute or two)…" >&2
			# In the checkout's dash/, not the caller's folder: rustup picks the toolchain from the folder cargo starts
			# in (its rust-toolchain.toml, up the tree), and the caller's may be the checkout of a PR under review.
			if ! (cd "${LIB_DIR%/lib}/dash" &&
				cargo install --locked --path "${LIB_DIR%/lib}/dash" --root "$tmp/root") >"$tmp/cargo.log" 2>&1; then
				tail -n 20 "$tmp/cargo.log" >&2
				cargo_err="cargo install failed (above)"
			else
				rc=0
				dash_stage "$tmp/root/bin/gh-pr-review-dash" "$want" || rc=$?
				[[ $rc != 2 ]] || return 1
				[[ $rc == 0 ]] || cargo_err="the build is ${got:-of an unknown version}, not $want"
			fi
		fi
	fi
	if [[ -z "$built" ]]; then
		if [[ "$prebuilt" == --from-source ]]; then
			echo "Error: could not build gh-pr-review-dash $want from source: $cargo_err." >&2
			echo "Install Rust 1.88 or newer (https://rustup.rs), then: gh pr-review dash --install --from-source" >&2
		else
			echo "Error: could not install gh-pr-review-dash $want: $prebuilt; from source: $cargo_err." >&2
			echo "Wait for the release dash-v$want (published a few minutes after the change is merged), or install Rust" >&2
			echo "1.88 or newer (https://rustup.rs) to build it; then: gh pr-review dash --install" >&2
		fi
		return 1
	fi
	dash_install_bin "$built" || return 1
	if [[ "$prebuilt" == "" ]]; then
		echo "Installed the prebuilt gh-pr-review-dash $want: $(dash_managed_bin)" >&2
	else
		echo "Installed gh-pr-review-dash $want, built from source: $(dash_managed_bin)" >&2
	fi
}

# Copies <file> into the managed binary's folder as a temporary file, mode 755, and runs it there for its version:
# not where it was made, since a temporary folder may be mounted noexec. When it prints <version>, it sets built (the
# caller's) to that file; else it removes it, sets got (the caller's) to the version it printed (empty: none) and fails
# (1). It fails (2), saying so, when it cannot write in that folder.
dash_stage() { # <file> <version>
	local dir part
	dir=$(dirname "$(dash_managed_bin)")
	if ! mkdir -p "$dir" || ! part=$(mktemp "$dir/.gh-pr-review-dash.XXXXXX"); then
		echo "Error: cannot write in $dir" >&2
		return 2
	fi
	if ! cp "$1" "$part" || ! chmod 755 "$part"; then
		rm -f "$part"
		echo "Error: cannot write in $dir" >&2
		return 2
	fi
	got=$(dash_bin_version "$part") || got=""
	if [[ "$got" == "$2" ]]; then
		built=$part
		return 0
	fi
	rm -f "$part"
	return 1
}

# Puts <file> (dash_stage's, in the same folder) in place of the managed binary in one rename.
dash_install_bin() { # <file>
	local dest
	dest=$(dash_managed_bin)
	if ! mv -f "$1" "$dest"; then
		rm -f "$1"
		echo "Error: cannot install $dest" >&2
		return 1
	fi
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
