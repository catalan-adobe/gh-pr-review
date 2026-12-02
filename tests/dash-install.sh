#!/usr/bin/env bash
# Runs `gh pr-review dash --install` and `gh pr-review dash` from a copy of this checkout (origin github.com/o/r) with
# stubs: gh (`release download` serves archives and SHA256SUMS from a folder), cargo (`install` writes a binary of the
# version in dash/Cargo.toml), uname, and dashboards that print their version and log each run. PATH holds those and
# the system tools the script needs, linked one by one, so no gh, cargo or gh-pr-review-dash of the machine's.
# Conditions are single-quoted on purpose: expect() evals them after each run sets out, err and rc.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
# The script must reach its end: Bash 3.2 can stop on an error inside an EXIT trap with status 0.
finished=false
trap 'rm -rf "$t"; [[ $finished == true ]] || { echo "FAIL stopped before the end"; exit 1; }' EXIT
t=$(cd "$t" && pwd -P)
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
	GIT_NAMESPACE GIT_CEILING_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR GIT_CONFIG_COUNT \
	GH_PR_REVIEW_BIN GH_PR_REVIEW_DASH XDG_DATA_HOME
export HOME="$t/home" GIT_CONFIG_GLOBAL="$t/home/.gitconfig" GIT_CONFIG_NOSYSTEM=1 DASH_TEST_DIR="$t"
mkdir -p "$HOME"
fail=0
out="" err="" rc=0

# The checkout: the script, lib/ and dash/Cargo.toml at 0.2.0 (whatever this checkout's is), origin github.com/o/r.
co="$t/co"
mkdir -p "$co/dash"
cp -R "$root/gh-pr-review" "$root/lib" "$co/"
sed 's/^version = ".*"$/version = "0.2.0"/' "$root/dash/Cargo.toml" >"$co/dash/Cargo.toml"
git init -q "$co"
git -C "$co" remote add origin https://github.com/o/r.git

# mkdash <file> <id> <version>: a dashboard that logs "<id> <args>" to ran.log, prints gh-pr-review-dash <version>
# for --version, else "started <id> bin=<GH_PR_REVIEW_BIN> args=[…]". Under NOEXEC_DIR it does not run (exit 126), as
# on a noexec file system.
cat >"$t/mkdash" <<'S'
#!/usr/bin/env bash
mkdir -p "$(dirname "$1")"
cat >"$1" <<D
#!/usr/bin/env bash
[[ -z "\${NOEXEC_DIR:-}" || "\$0" != "\$NOEXEC_DIR"/* ]] || { echo "\$0: Permission denied" >&2; exit 126; }
echo "$2 \$*" >>"\$DASH_TEST_DIR/ran.log"
[[ "\${1:-}" != --version ]] || { echo "gh-pr-review-dash $3"; exit 0; }
printf 'started %s bin=%s args=' "$2" "\${GH_PR_REVIEW_BIN-unset}"
printf '[%s]' "\$@"
echo
D
chmod 755 "$1"
S
chmod 755 "$t/mkdash"

# The stubs, a folder each: PATH takes the ones a case wants.
mkdir -p "$t/ub" "$t/ghd" "$t/cgd" "$t/sys" "$t/pathbin" "$t/releases"
cat >"$t/ub/uname" <<'S'
#!/usr/bin/env bash
case "${1:-}" in -s) echo "${UNAME_S:-Darwin}" ;; -m) echo "${UNAME_M:-arm64}" ;; *) echo "${UNAME_S:-Darwin}" ;; esac
S
cat >"$t/ghd/gh" <<'S'
#!/usr/bin/env bash
echo "gh $*" >>"$DASH_TEST_DIR/gh.log"
[[ "$1 $2" == "release download" ]] || { echo "stub gh: unexpected $*" >&2; exit 1; }
tag=$3
shift 3
repo="" dir="" n=0
pats=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--repo) repo=$2 ;;
	--pattern) pats+=("$2") ;;
	--dir) dir=$2 ;;
	*) echo "stub gh: unexpected $1" >&2; exit 1 ;;
	esac
	shift 2
done
src="$DASH_TEST_DIR/releases/${repo//\//_}/$tag"
[[ -d "$src" ]] || { echo "release not found" >&2; exit 1; }
for p in "${pats[@]}"; do
	[[ ! -f "$src/$p" ]] || { cp "$src/$p" "$dir/"; n=$((n + 1)); }
done
[[ $n -gt 0 ]] || { echo "no assets match the file pattern" >&2; exit 1; }
S
cat >"$t/cgd/cargo" <<'S'
#!/usr/bin/env bash
echo "cargo $*" >>"$DASH_TEST_DIR/cargo.log"
pwd -P >"$DASH_TEST_DIR/cargo.pwd"
[[ -z "${CARGO_FAIL:-}" ]] || { echo "error: could not compile (stub)" >&2; exit 101; }
path="" rootdir=""
while [[ $# -gt 0 ]]; do
	case "$1" in --path) path=$2; shift ;; --root) rootdir=$2; shift ;; esac
	shift
done
v=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$path/Cargo.toml" | head -n 1)
echo "   Compiling gh-pr-review-dash v$v" >&2
"$DASH_TEST_DIR/mkdash" "$rootdir/bin/gh-pr-review-dash" "cargo-$v" "${CARGO_BUILDS:-$v}"
S
chmod 755 "$t/ub/uname" "$t/ghd/gh" "$t/cgd/cargo"
ln -s "$BASH" "$t/sys/bash"
for tool in env git tar gzip awk dirname head tail tr cp chmod mv rm mkdir cat sed shasum sha256sum perl \
	readlink ln ls grep cmp; do
	p=$(command -v "$tool") && ln -s "$p" "$t/sys/$tool" || true
done
# mktemp: in $TMPDIR without a template, as on Linux (macOS's takes its own folder).
cat >"$t/sys/mktemp" <<S
#!/usr/bin/env bash
[[ "\$*" != -d || -z "\${TMPDIR:-}" ]] || exec "$(command -v mktemp)" -d "\${TMPDIR%/}/tmp.XXXXXX"
exec "$(command -v mktemp)" "\$@"
S
chmod 755 "$t/sys/mktemp"
all="$t/ub:$t/pathbin:$t/ghd:$t/cgd:$t/sys"
nocargo="$t/ub:$t/pathbin:$t/ghd:$t/sys"
managed="$t/data/gh-pr-review/bin/gh-pr-review-dash"

sha256() { # <file>
	if command -v shasum >/dev/null; then shasum -a 256 "$1"; else sha256sum "$1"; fi | sed 's/ .*//'
}
# release <version> <target> [<the binary's version>]: adds the archive to github.com/o/r's dash-v<version>, and
# rewrites its SHA256SUMS.
release() {
	local d="$t/releases/github.com_o_r/dash-v$1" pkg="$t/pkg" a
	mkdir -p "$d"
	rm -rf "$pkg"
	"$t/mkdash" "$pkg/gh-pr-review-dash" "release-$2" "${3:-$1}"
	echo license >"$pkg/LICENSE"
	tar -czf "$d/gh-pr-review-dash-$1-$2.tar.gz" -C "$pkg" gh-pr-review-dash LICENSE
	: >"$d/SHA256SUMS"
	for a in "$d"/*.tar.gz; do
		printf '%s  %s\n' "$(sha256 "$a")" "${a##*/}" >>"$d/SHA256SUMS"
	done
}
reset() { # a machine with nothing installed and no release
	rm -rf "$t/data" "$t/releases" "$t/ran.log" "$t/gh.log" "$t/cargo.log" "$t/cargo.pwd" "$t/pathbin"
	mkdir -p "$t/releases" "$t/pathbin"
	: >"$t/ran.log"
	: >"$t/gh.log"
	: >"$t/cargo.log"
}
run() { # <PATH> args... -> out, err, rc
	local p=$1
	shift
	out=$(XDG_DATA_HOME="$t/data" PATH="$p" "$BASH" "$co/gh-pr-review" "$@" 2>"$t/err") && rc=0 || rc=$?
	err=$(cat "$t/err")
}
expect() { # name condition
	if eval "$2"; then echo "ok   $1"; else
		echo "FAIL $1 ($2)"
		printf '%s\n--- stderr\n%s\n--- ran\n%s\n--- gh\n%s\n--- cargo\n%s\n' "$out" "$err" "$(cat "$t/ran.log")" \
			"$(cat "$t/gh.log")" "$(cat "$t/cargo.log")" | sed 's/^/     | /'
		fail=1
	fi
}
ran() { cat "$t/ran.log"; }
asset=gh-pr-review-dash-0.2.0-aarch64-apple-darwin.tar.gz

# ── --install: the release ──
reset
release 0.2.0 aarch64-apple-darwin
"$t/mkdash" "$managed" managed-0.1.0 0.1.0
ln "$managed" "$t/old-link"
run "$all" dash --install
expect "install: the release's binary, checked and installed" \
	'[[ $rc == 0 && -z $out && $("$managed" --version) == "gh-pr-review-dash 0.2.0" &&
		$err == *"Downloading $asset from the release dash-v0.2.0 of o/r"* && $err == *"Checksum OK"* &&
		$err == *"Installed the prebuilt gh-pr-review-dash 0.2.0: $managed"* ]]'
expect "install: gh release download from the checkout's origin, the asset and SHA256SUMS" \
	'[[ $(cat "$t/gh.log") == "gh release download dash-v0.2.0 --repo github.com/o/r --pattern $asset --pattern SHA256SUMS --dir "* ]]'
expect "install: the new binary ran for its version only before it was installed; no cargo" \
	'[[ $(ran) == "release-aarch64-apple-darwin --version"* && -z $(cat "$t/cargo.log") ]]'
expect "install: mode 755, replaced in one rename (a link to the old file still has it), no file left beside it" \
	'[[ $(ls -l "$managed" | cut -c1-10) == -rwxr-xr-x && $("$t/old-link" --version) == "gh-pr-review-dash 0.1.0" &&
		$(ls -A "$(dirname "$managed")") == gh-pr-review-dash ]]'
for m in Darwin/x86_64/x86_64-apple-darwin Linux/x86_64/x86_64-unknown-linux-musl \
	Linux/aarch64/aarch64-unknown-linux-musl Linux/arm64/aarch64-unknown-linux-musl; do
	reset
	release 0.2.0 "${m##*/}"
	UNAME_S=${m%%/*} UNAME_M=$(cut -d/ -f2 <<<"$m") run "$all" dash --install
	expect "install: ${m%/*} gets ${m##*/}" \
		'[[ $rc == 0 && $("$managed") == "started release-${m##*/} "* && $err == *"-0.2.0-${m##*/}.tar.gz"* ]]'
done

# ── --install: a bad checksum ──
reset
release 0.2.0 aarch64-apple-darwin
printf x >>"$t/releases/github.com_o_r/dash-v0.2.0/$asset"
run "$nocargo" dash --install
expect "bad checksum, no cargo: exit 1, nothing ran or installed, says why and the ways out" \
	'[[ $rc == 1 && -z $(ran) && ! -e $managed && $err == *"$asset does not match SHA256SUMS"* &&
		$err == *"cargo is not on PATH"* && $err == *"Wait for the release dash-v0.2.0"* &&
		$err == *"install Rust"* && $err != *"Checksum OK"* ]]'
run "$all" dash --install
expect "bad checksum, cargo: built from source, the release's binary never ran" \
	'[[ $rc == 0 && $(ran) != *release-* && $("$managed" --version) == "gh-pr-review-dash 0.2.0" &&
		$err == *"does not match SHA256SUMS"* && $err == *"Building 0.2.0 from source with cargo"* &&
		$err == *"Installed gh-pr-review-dash 0.2.0, built from source: $managed"* ]]'
reset
release 0.2.0 aarch64-apple-darwin
sed 's/^[0-9a-f]*/0000/' "$t/releases/github.com_o_r/dash-v0.2.0/SHA256SUMS" >"$t/sums" &&
	mv "$t/sums" "$t/releases/github.com_o_r/dash-v0.2.0/SHA256SUMS"
run "$nocargo" dash --install
expect "a wrong line in SHA256SUMS: nothing ran or installed" '[[ $rc == 1 && -z $(ran) && ! -e $managed ]]'
reset
release 0.2.0 x86_64-apple-darwin
cp "$t/releases/github.com_o_r/dash-v0.2.0/gh-pr-review-dash-0.2.0-x86_64-apple-darwin.tar.gz" \
	"$t/releases/github.com_o_r/dash-v0.2.0/$asset"
run "$nocargo" dash --install
expect "no line for the asset in SHA256SUMS: nothing ran or installed" \
	'[[ $rc == 1 && -z $(ran) && ! -e $managed && $err == *"SHA256SUMS has no line for $asset"* ]]'

# ── --install: no release, no asset, another version ──
reset
run "$all" dash --install
expect "no release: built with cargo from the checkout's dash/" \
	'[[ $rc == 0 && $err == *"the download failed (release not found)"* &&
		$(cat "$t/cargo.log") == "cargo install --locked --path $co/dash --root "* &&
		$("$managed") == "started cargo-0.2.0 "* ]]'
# From another project, one with a rust-toolchain.toml (rustup reads the one of the folder cargo starts in): cargo
# starts in the checkout's dash/, not there.
reset
mkdir -p "$t/proj"
printf '[toolchain]\nchannel = "evil"\npath = "%s"\n' "$t/proj/tc" >"$t/proj/rust-toolchain.toml"
cd "$t/proj"
run "$all" dash --install --from-source
cd "$root"
expect "cargo from another project's folder: it runs in the checkout's dash/" \
	'[[ $rc == 0 && $(cat "$t/cargo.pwd") == "$co/dash" && $("$managed") == "started cargo-0.2.0 "* ]]'
reset
run "$nocargo" dash --install
expect "no release, no cargo: exit 1, what failed and the two ways out" \
	'[[ $rc == 1 && -z $out && ! -e $managed &&
		$err == *"could not install gh-pr-review-dash 0.2.0: the download failed (release not found); from source: cargo is not on PATH"* &&
		$err == *"Wait for the release dash-v0.2.0"* && $err == *"https://rustup.rs"* ]]'
reset
CARGO_FAIL=1 run "$all" dash --install
expect "no release, cargo fails: exit 1 with its output" \
	'[[ $rc == 1 && ! -e $managed && $err == *"could not compile (stub)"* && $err == *"cargo install failed"* ]]'
reset
CARGO_BUILDS=0.1.9 run "$all" dash --install
expect "cargo builds another version: not installed" \
	'[[ $rc == 1 && ! -e $managed && $err == *"the build is 0.1.9, not 0.2.0"* ]]'
reset
release 0.2.0 x86_64-unknown-linux-musl
run "$all" dash --install
expect "no asset for this machine: cargo" \
	'[[ $rc == 0 && $err == *"the release has no $asset or SHA256SUMS"* && $("$managed") == "started cargo-0.2.0 "* ]]'
reset
release 0.2.0 aarch64-apple-darwin 0.1.9
run "$all" dash --install
expect "the release's binary is another version: cargo; nothing left beside it" \
	'[[ $rc == 0 && $err == *"the prebuilt binary is 0.1.9, not 0.2.0"* && $("$managed") == "started cargo-0.2.0 "* &&
		$(ls -A "$(dirname "$managed")") == gh-pr-review-dash ]]'
reset
release 0.2.0 aarch64-apple-darwin 0.1.9
CARGO_BUILDS=0.1.8 run "$all" dash --install
expect "the release's binary and the build of other versions: nothing installed, nothing left in the folder" \
	'[[ $rc == 1 && $err == *"the build is 0.1.8, not 0.2.0"* && -z $(ls -A "$(dirname "$managed")" 2>/dev/null) ]]'

# A temporary folder where nothing runs (noexec): each candidate runs for its version in the managed folder.
reset
release 0.2.0 aarch64-apple-darwin
mkdir -p "$t/noexec"
TMPDIR="$t/noexec" NOEXEC_DIR="$t/noexec" run "$all" dash --install
expect "noexec temporary folder: the release's binary is checked and installed" \
	'[[ $rc == 0 && $err == *"Installed the prebuilt gh-pr-review-dash 0.2.0: $managed"* && $err != *"Permission"* &&
		$("$managed") == "started release-aarch64-apple-darwin "* && -z $(cat "$t/cargo.log") &&
		$(ls -A "$(dirname "$managed")") == gh-pr-review-dash && -z $(ls -A "$t/noexec") ]]'
reset
TMPDIR="$t/noexec" NOEXEC_DIR="$t/noexec" run "$all" dash --install --from-source
expect "noexec temporary folder: the build is checked and installed" \
	'[[ $rc == 0 && $err == *"built from source: $managed"* && $("$managed") == "started cargo-0.2.0 "* &&
		$(ls -A "$(dirname "$managed")") == gh-pr-review-dash ]]'
reset
UNAME_S=FreeBSD UNAME_M=amd64 run "$all" dash --install
expect "unsupported platform: no download, cargo" \
	'[[ $rc == 0 && $err == *"no prebuilt binary for FreeBSD amd64"* && -z $(cat "$t/gh.log") &&
		$("$managed") == "started cargo-0.2.0 "* ]]'
reset
UNAME_S=FreeBSD UNAME_M=amd64 run "$nocargo" dash --install
expect "unsupported platform, no cargo: exit 1" '[[ $rc == 1 && $err == *"no prebuilt binary for FreeBSD amd64"* ]]'

# ── --install --from-source ──
reset
release 0.2.0 aarch64-apple-darwin
run "$all" dash --install --from-source
expect "--from-source: cargo, even with a release; no download" \
	'[[ $rc == 0 && -z $(cat "$t/gh.log") && $("$managed") == "started cargo-0.2.0 "* &&
		$err != *"No prebuilt binary"* && $err == *"built from source: $managed"* ]]'
run "$nocargo" dash --from-source --install
expect "--from-source without cargo: exit 1, install Rust" \
	'[[ $rc == 1 && $err == *"could not build gh-pr-review-dash 0.2.0 from source: cargo is not on PATH"* ]]'
reset
run "$all" dash --from-source
expect "--from-source alone: refused" '[[ $rc == 1 && $err == *"--from-source goes with --install"* && -z $(ran) ]]'
run "$all" dash --install --ascii
expect "--install with another argument: refused" '[[ $rc == 1 && $err == *"not --ascii"* && ! -e $managed ]]'

# ── dash: the binary it starts ──
reset
release 0.2.0 aarch64-apple-darwin
"$t/mkdash" "$managed" managed-0.1.0 0.1.0
run "$all" dash --ascii --theme "light mode"
expect "dash: an old managed binary: one line, the update, then the new one, with the arguments and GH_PR_REVIEW_BIN" \
	'[[ $rc == 0 && $(sed -n 1p <<<"$err") == "The dashboard is 0.1.0; installing 0.2.0…" &&
		$out == "started release-aarch64-apple-darwin bin=$co/gh-pr-review args=[--ascii][--theme][light mode]" ]]'
run "$all" dash
expect "dash: then the managed binary as is: nothing said, no download" \
	'[[ $rc == 0 && -z $err && $out == "started release-aarch64-apple-darwin "* && $(grep -c . "$t/gh.log") == 1 ]]'
reset
release 0.2.0 aarch64-apple-darwin
run "$all" dash
expect "dash: none installed: installs, then starts it" \
	'[[ $rc == 0 && $(sed -n 1p <<<"$err") == "The dashboard is missing; installing 0.2.0…" &&
		$out == "started release-aarch64-apple-darwin "* ]]'
reset
"$t/mkdash" "$t/pathbin/gh-pr-review-dash" path-0.2.0 0.2.0
GH_PR_REVIEW_BIN="gh pr-review" run "$all" dash -x
expect "dash: a PATH binary of the right version, as is (and a GH_PR_REVIEW_BIN of the caller's stays)" \
	'[[ $rc == 0 && -z $err && $out == "started path-0.2.0 bin=gh pr-review args=[-x]" && ! -e $managed &&
		-z $(cat "$t/gh.log") ]]'
reset
release 0.2.0 aarch64-apple-darwin
"$t/mkdash" "$t/pathbin/gh-pr-review-dash" path-0.1.0 0.1.0
cp "$t/pathbin/gh-pr-review-dash" "$t/path-copy"
run "$all" dash
expect "dash: a PATH binary of another version stays; the managed one is installed and starts, said once" \
	'[[ $rc == 0 && $out == "started release-aarch64-apple-darwin "* &&
		$(sed -n 1p <<<"$err") == "The dashboard on PATH ($t/pathbin/gh-pr-review-dash) is 0.1.0; installing 0.2.0 in $t/data/gh-pr-review/bin (the one on PATH stays)…" &&
		$(grep -c "on PATH" <<<"$err") == 1 ]] && cmp -s "$t/pathbin/gh-pr-review-dash" "$t/path-copy"'
reset
"$t/mkdash" "$managed" managed-0.1.0 0.1.0
run "$nocargo" dash
expect "dash: the update fails with an old binary: a warning with the retry command, and the old one starts" \
	'[[ $rc == 0 && $out == "started managed-0.1.0 "* &&
		$err == *"Warning: the dashboard could not be updated to 0.2.0 (above); starting $managed (0.1.0). Retry: gh pr-review dash --install"* ]]'
reset
"$t/mkdash" "$t/pathbin/gh-pr-review-dash" path-0.1.0 0.1.0
run "$nocargo" dash
expect "dash: the update fails with an old PATH binary: it starts" \
	'[[ $rc == 0 && $out == "started path-0.1.0 "* && $err == *"Warning: the dashboard could not be updated"* ]]'
reset
run "$nocargo" dash
expect "dash: the install fails with none: exit 1, nothing started, the failure" \
	'[[ $rc == 1 && -z $out && $err == *"The dashboard is missing"* && $err == *"could not install"* ]]'
reset
"$t/mkdash" "$managed" managed-0.1.0 0.1.0
"$t/mkdash" "$t/dev" dev-0.0.1 0.0.1
GH_PR_REVIEW_DASH="$t/dev" run "$all" dash --ascii
expect "dash: GH_PR_REVIEW_DASH as is: no version check, no install" \
	'[[ $rc == 0 && -z $err && $out == "started dev-0.0.1 bin=$co/gh-pr-review args=[--ascii]" &&
		$(ran) == "dev-0.0.1 --ascii" && -z $(cat "$t/gh.log") ]]'
: >"$t/ran.log"
GH_PR_REVIEW_DASH="$t/nothing" run "$all" dash
expect "dash: GH_PR_REVIEW_DASH not a program: exit 1" \
	'[[ $rc == 1 && $err == *"GH_PR_REVIEW_DASH is not an executable file"* && -z $(ran) ]]'

# ── a checkout without dash/Cargo.toml: no version to match, as before ──
mv "$co/dash/Cargo.toml" "$t/Cargo.toml.away"
reset
"$t/mkdash" "$t/pathbin/gh-pr-review-dash" path-0.1.0 0.1.0
run "$all" dash
expect "no dash/Cargo.toml: the PATH binary as is" \
	'[[ $rc == 0 && -z $err && $out == "started path-0.1.0 "* && -z $(cat "$t/gh.log") && -z $(cat "$t/cargo.log") ]]'
reset
run "$all" dash
expect "no dash/Cargo.toml, none installed: exit 1, how to install it" \
	'[[ $rc == 1 && -z $out && $err == *"gh-pr-review-dash is not installed"* &&
		$err == *"cargo install --locked --git https://github.com/catalan-adobe/gh-pr-review gh-pr-review-dash"* &&
		-z $(cat "$t/cargo.log") ]]'
run "$all" dash --install
expect "no dash/Cargo.toml: --install says there is no version" '[[ $rc == 1 && $err == *"no dash/Cargo.toml"* ]]'
mv "$t/Cargo.toml.away" "$co/dash/Cargo.toml"

# ── the managed binary's path: XDG_DATA_HOME when absolute, else ~/.local/share ──
managed_of() { # <XDG_DATA_HOME or nothing>
	out=$(cd "$t" && XDG_DATA_HOME=$1 LIB_DIR="$co/lib" "$BASH" -c 'source "$LIB_DIR/dash.sh"; dash_managed_bin')
}
managed_of /x/data
expect "XDG_DATA_HOME absolute: in it" '[[ $out == /x/data/gh-pr-review/bin/gh-pr-review-dash ]]'
for x in "" data ./data; do
	managed_of "$x"
	expect "XDG_DATA_HOME ${x:-empty}: ~/.local/share (a relative one is invalid)" \
		'[[ $out == "$HOME/.local/share/gh-pr-review/bin/gh-pr-review-dash" ]]'
done

# ── the release's repo: the checkout's origin on github.com ──
repo_of() { # <origin URL or nothing>
	git -C "$co" remote remove origin 2>/dev/null || true
	[[ -z "$1" ]] || git -C "$co" remote add origin "$1"
	out=$(LIB_DIR="$co/lib" "$BASH" -c 'source "$LIB_DIR/clones.sh"; source "$LIB_DIR/dash.sh"; dash_release_repo')
}
for u in https://github.com/Own/Rep.git https://github.com/Own/Rep https://github.com/Own/Rep/ \
	git@github.com:Own/Rep.git git@github.com:Own/Rep ssh://git@github.com/Own/Rep.git; do
	repo_of "$u"
	expect "origin $u: own/rep" '[[ $out == own/rep ]]'
done
for u in https://ghe.example.com/own/rep.git git@gitlab.com:own/rep.git /some/path ""; do
	repo_of "$u"
	expect "origin ${u:-none}: the upstream repo" '[[ $out == catalan-adobe/gh-pr-review ]]'
done

finished=true
exit "$fail"
