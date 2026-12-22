# gh-pr-review

AI code review for any GitHub pull request, as a `gh` CLI extension.
Clones the PR, hands the full checkout to a headless
[pi](https://github.com/earendil-works/pi) agent running GPT‑6.3 Astra on Azure Foundry by default,
and prints a structured review — optionally posting it as a PR
review.

First, before anything costs a model call, the run asks GitHub whether the PR can be merged as it is. A PR with
conflicts, or behind a base that requires an up-to-date branch, is not reviewed: its author is told in a PR comment
(see [Merge check](#merge-check)).

A review has two passes. First, the agent acts as the repository's
long-time maintainer and judges the approach: does this change belong
here, built this way? It is told to read the repository's own rules (`AGENTS.md`,
`CLAUDE.md`, `REVIEW.md`, ADRs) at the base commit. It forms its own view
of the change, and only then reads the PR description.

Its verdict is Sound, Questionable or Rethink. A Rethink stops the run there and posts
the approach feedback alone. Otherwise a second pass reviews the code
line by line.

The code review judges severity by likelihood × impact, not by category.
Critical is for failures likely in normal use, or exploitable by an outside
attacker, that lose data, open a security hole or break core functionality.
A defect that needs concurrent misuse, an unusual configuration, a local
adversary or another bug first is Minor. At most 5 new Important findings are
raised. Only an open Critical finding stops an approval: open Important and
Minor findings are follow-ups.

Every finding has an origin: `introduced` (the PR's changes cause it),
`reachable` (code the PR did not change, whose failure the PR makes reachable)
or `pre-existing` (it fails the same way without the PR). Only introduced
problems are the PR's to fix. A reachable or pre-existing Important or Minor
problem goes to a folded **Later** list, and posting the review files it in the
PR's [follow-up issue](#the-follow-up-issue), so later rounds don't raise it
again. A Critical problem is never Later, and in a full round neither is one
on a line the PR changes: the tool lists those lines (`git diff -U0` from the
merge base) and checks every Later item against them. A later round keeps its
own rule (below): outside what changed since the previous round, only Critical
findings block, so a problem earlier rounds missed on a line the PR changes is
Later there, recorded and filed as `introduced`.

> **The default model requires Azure Foundry access.** If you don't have it, use `--model` or
> `GH_PR_REVIEW_MODEL` to select another model configured in pi.

## Install

```
gh extension install catalan-adobe/gh-pr-review
gh pr-review --doctor
```

`--doctor` checks CLI prerequisites and whether Pi lists the selected `azure-openai` model with extensions disabled.
It doesn't send an inference request or verify that the deployment grants you access. Once the checks pass and your
model access is set up:

```
gh pr-review https://github.com/owner/repo/pull/42
```

`gh pr-review dash` starts the terminal dashboard: your PRs by repository, each with its next action's stage (NOW,
HAND, WAIT) and what to do, the PRs on hold last (see [dash/README.md](dash/README.md)). `v` groups them by lane
instead, `L` moves the selected PR to a lane (or drag it onto one with the mouse, in the lane view), `H` holds a PR or
a lane, and the palette's `:lanes` renames, deletes and reorders lanes. The first run installs it, and the first run
after a `gh extension upgrade` that changed it updates it (see [Usage](#usage)).

To read a review before it goes to GitHub, press `p` on the PR instead of `r`. When the preview finishes, open Jobs
(`J`), select the preview, and press `P` to read it or post the saved review. See [Dashboard Jobs](dash/README.md#jobs).

## Requirements

| What | Why | Get it |
| --- | --- | --- |
| `gh` (authenticated) | PR metadata, posting comments, this extension | `gh auth login` |
| `git` 2.31+, `jq` | clone + JSON plumbing (the reviewer's read-only git needs `GIT_CONFIG_COUNT`, git 2.31) | `brew install jq` |
| Node 22+ | runtime for pi | https://nodejs.org |
| `pi` | headless review agent | `npm install -g @earendil-works/pi-coding-agent` |
| Access to a model configured in pi | model inference | See [Set up the default model](#set-up-the-default-model), or select another pi model |

### Set up the default model

In Pi's user-level `~/.pi/agent/models.json`, register the `gpt-6.3-astra` deployment on the `azure-openai` provider
using the `openai-responses` API.
Configure the provider to reach `https://ec-dev-ai-foundry-resource.services.ai.azure.com/openai/v1` (or your
local proxy for that endpoint) and authenticate with credentials that have inference access to the deployment.
Verify that `pi --no-extensions --list-models gpt-6.3-astra` shows `azure-openai` and `gpt-6.3-astra` on the same row.

If you use GitHub Copilot instead, sign in with `pi` → `/login` → GitHub Copilot and set
`GH_PR_REVIEW_MODEL=github-copilot/gpt-5.6-sol` in your environment. If you previously set a dashboard model (for
example, 6.2 Astra), press `m` in the dashboard and clear it to use the CLI's default.

## Usage

```
gh pr-review <PR-URL | PR-number> [options]
```

Inside a repo clone, a bare number works: `gh pr-review 42`.

```
gh pr-review rounds <PR-URL | PR-number> [--json] [-u <login>]
gh pr-review notice <PR-URL | PR-number> [-u <login>] [-y] [--revision <revision>]
gh pr-review show <PR-URL | PR-number> --json [-u <login>]
gh pr-review delta <PR-URL> [--color]
gh pr-review session <PR-URL> [--error-file <file>] -- <program> [<arg>...]
gh pr-review status [--json | --md] [--all] [--stale-days <n>] [--mine | --reviewing] [-u <login>]
gh pr-review poll [--since <etags>] [--timeout <seconds>] [-u <login>]
gh pr-review shepherd [--pr <PR-URL>] [--dry-run] [-u <login>] [--model <id>]
gh pr-review shepherd inbox [--json] | approve <id> [--revision <revision>] [-y] | edit <id> | reject <id> [--reason <text>]
gh pr-review gc [--dry-run] [-u <login>]
gh pr-review hold [--json] | hold <PR>... [--note <text>] | unhold <PR>...
gh pr-review lane [--json] | lane set <lane> <PR>... | lane unset <PR>... | lane new <lane> | lane rename <lane> <name>
gh pr-review lane delete <lane> | lane move <lane> <position> | lane hold <lane> [--note <text>] | lane unhold <lane>
gh pr-review dash [--ascii] [--theme auto|dark|light]
gh pr-review dash --install [--from-source]
gh pr-review --default-model
```

`rounds` shows a PR's round history (see [Round history](#round-history)). `notice` posts the merge check's notice
alone (see [Merge check](#merge-check)). `show` prints one PR in full as JSON, for
the terminal dashboard and scripts (see [One PR as JSON](#one-pr-as-json)). `delta` prints what changed since the
last round (see [The delta since the last round](#the-delta-since-the-last-round)). `session` runs a program in the
review worktree under the PR's locks (see [A session in the review worktree](#a-session-in-the-review-worktree)). `status` lists your open PRs and the
next action on each (see [Status](#status)); `poll` says whether GitHub's notifications changed since the last poll, which
the dashboard reads the status again on (see [Polling for changes](#polling-for-changes)). `shepherd` drafts the next move for stuck PRs, which you approve, edit or
reject (see [Shepherd](#shepherd)). `gc` removes the review worktrees and private refs of merged and closed PRs
(see [Cleaning up](#cleaning-up)). `hold` puts PRs on hold and `lane` groups them, across repositories (see [On hold
and lanes](#on-hold-and-lanes)). `dash` starts the terminal dashboard, `gh-pr-review-dash`, a separate Rust program
in [dash/](dash/README.md) (see [The dashboard's binary](#the-dashboards-binary)). `--default-model` prints the model a run uses without `--model` (`GH_PR_REVIEW_MODEL`, else the built-in
default), one line and nothing else: the dashboard shows it.

| Option | Default | Purpose |
| --- | --- | --- |
| `--model <id>` | `azure-openai/gpt-6.3-astra` | Any pi model ID |
| `-u`, `--user <login>` | active `gh` account | Use another logged-in `gh` account for this run only, a login of the PR URL's host (see GitHub Enterprise below); global `gh auth` is not changed |
| `--no-post` | posting on (with confirm) | Print the review only |
| `--instructions <text>` | none | Extra guidance for both passes, for example `"Focus on db/; skip style nits"`. For a file: `--instructions "$(cat notes.md)"`. The tool does not post them, and the reviewer is told not to quote them, but the review can still reflect them: use `--no-post` to preview a review shaped by sensitive notes |
| `--skip-approach` | off | Skip the maintainer's approach pass and run the code review only, for example when the approach is already agreed |
| `--decision <d>` | from verdict | `comment`, `approve`, `request-changes`. Unset: an approach verdict of Rethink → request-changes. Otherwise the last "Ready to merge?" line decides: No → request-changes; Yes, bare or qualified (Yes with fixes, Yes, with fixes, …) → approve only when the round's record shows 0 open Critical findings, its open Important and Minor findings being follow-ups (comment when a Critical finding is open, or when the count is unknown, as for a code review read from its Markdown with no severity section; a valid empty findings block is a known zero, and approves); anything else → comment. On your own PR it is always comment. `-y` submits the decision without asking |
| `-y`, `--yes` | off | Skip the confirmations. A loop-check stop then exits with code 3, and no new commits with code 5, instead of asking; a PR that can't be merged gets its notice without asking (exit 8) |
| `--check` | off | Run only the checks: the merge check and the loop check (see below), and exit 0, 3, 5 or 8. No clone, no model call, nothing posted |
| `--json` | off | With `--check`: print the decision as JSON on stdout |
| `--force-round` | off | Run a round even when the loop check stops it or nothing changed |
| `--skip-merge-check` | off | Review the PR even when GitHub can't merge it as it is (see [Merge check](#merge-check)) |
| `--no-merge-notice` | off | When GitHub can't merge the PR, stop without posting the notice to its author (the dashboard's rounds: it shows the notice first) |
| `--full` | off | Review the whole PR again, as in round 1. Earlier findings are still re-checked by ID |
| `--clone <path>` | looked up | Review in a worktree of this local clone (see [Where reviews run](#where-reviews-run)) |
| `--fresh` | off | Review in a throwaway depth-50 clone in the run folder, as earlier versions did |
| `--doctor` | — | Check prerequisites, print the state folder, the config file and the clone roots, and exit |
| `--default-model` | — | Print the model a run uses without `--model` and exit, with no `gh`, `git` or pi call. It goes alone: with any other argument, in any order, it is refused before anything else (after `session … --` it is the program's) |

Environment variables: `GH_PR_REVIEW_MODEL` (default model),
`GH_PR_REVIEW_USER` (default `--user`),
`GH_PR_REVIEW_PI_EXTENSION` (path to a pi extension to load during
review), `GH_PR_REVIEW_DASH` (the dashboard's binary, see below), `GITHUB_TOKEN` (private repo clones; `gh` auth usually
suffices).

GitHub Enterprise: pass the full PR URL (e.g. `https://git.example.com/o/r/pull/1`)
after `gh auth login --hostname git.example.com`. Without `--user`, each host uses
its own stored `gh` login, and a run stops before contacting a host other than
github.com that `gh` stores no login for and `GH_HOST` does not name (`gh has no login
for <host>`): a token in `GH_ENTERPRISE_TOKEN` never goes to a host only the URL names.
`--user` (or `GH_PR_REVIEW_USER`) selects a login of the PR URL's host,
whatever host `GH_HOST` names: a review run (`--check` included),
`rounds` and `show` look it up on that host (`gh auth token --hostname <host> --user
<login>`) and use its token for every call there, the post included, and a run with
no such login there stops before anything else, naming the host. A bare PR number
selects a github.com login. `gc` looks the login up on each PR's host too (see
[Cleaning up](#cleaning-up)). `status`'s `-u` is a login on the host it reads (below).
Git's clones and fetches for a review run ask `gh auth git-credential` for a login on
the PR's host only (its HTTPS URL), with no other credential helper: a mirror that an
`insteadOf` rule of yours sends them to gets no token from the run. Every git command
a run starts, checkouts included, runs without `GH_TOKEN`, `GITHUB_TOKEN`,
`GH_ENTERPRISE_TOKEN` and `GITHUB_ENTERPRISE_TOKEN` and without a password prompt
(`GIT_ASKPASS`, `SSH_ASKPASS`, the terminal): only that helper gets the token.

### The dashboard's binary

`gh pr-review dash` runs the dashboard of the version in its own checkout's `dash/Cargo.toml`, installed in
`${XDG_DATA_HOME:-~/.local/share}/gh-pr-review/bin/gh-pr-review-dash`. When that binary is missing or of another
version, as after a `gh extension upgrade` that changed the dashboard, it says so in one line and runs
`dash --install` first. When that fails, it starts the binary it had, with a warning; with none, it fails (exit 1).
So the dashboard updates itself on launch, only on the first launch after the checkout's dashboard version changes:
that launch waits for the download (seconds) or, before the release is published, a cargo build (a minute or two);
every other launch costs one `--version` run of the binary. To opt out, set `GH_PR_REVIEW_DASH=<path>` (no version
check, no update); a `gh-pr-review-dash` on `PATH` of the right version is also used as is, when none is installed.

`gh pr-review dash --install` installs that version:

1. The prebuilt binary of the release `dash-v<version>` of the checkout's GitHub repo, for macOS (Apple silicon,
   Intel) and Linux (x86_64, aarch64), downloaded with `gh release download`. Nothing runs before its checksum
   matches the release's `SHA256SUMS`, and it must print that version for `--version`.
2. Else (no release of that version yet, another platform, a failed download or check), a build of the checkout's
   `dash/` with `cargo install` (Rust 1.88 or newer). `--from-source` builds it without trying the release.

It prints each step and where it installed the binary. A `gh-pr-review-dash` on `PATH` is used when there is no
installed one and it is of the right version; one of another version stays as it is, and the installed one is used.
`GH_PR_REVIEW_DASH=<path>` runs that binary as is, with no version check, for working on the dashboard.

Note: `gh pr review` (spaces) is GitHub's built-in approve/comment
command; `gh pr-review` (hyphen) is this extension. They coexist.

## What a review looks like

```
### Approach

**What it does:** Adds a second export format inside the JSON exporter ...
**Fit with the repo:** The README documents `Exporter` as the extension
point; this PR branches inside the JSON exporter instead ...
**Alternatives:** (1) A new `CsvExporter` ... (2) As-is: ...
**Questions for the author:** ...

**Approach:** Questionable

### Strengths
- **[src/session.ts:88]** Clean teardown path: the abort controller ...

### Issues

#### 🚨 Critical (Must Fix Before Merge)
- **[src/api.ts:141]** Webhook payload is trusted without signature
  verification ...

#### ⚠️ Important (Should Fix)
...

**Ready to merge?** No
```

## Where reviews run

### The clone

The review runs in a worktree of a local clone of the repository. The run looks for the clone in this order, and
prints the one it picked:

1. `--clone <path>`. A clone it can't use (see below) is an error.
2. The config's `clones` map (see [The config file](#the-config-file)). A clone it can't use is skipped, with a note.
3. The clone that the last scan picked for the repo, kept in `<state>/clones.json`, while it is still usable and
   still has a matching remote.
4. A scan of the config's `roots` (default `["~/repos"]`) for clones up to 4 folders below a root (not in
   `node_modules` or `*.reviews` folders): the newest-fetched clone with a matching remote. Clones it can't use are
   skipped, with a note.
5. A cache clone, `${XDG_CACHE_HOME:-~/.cache}/gh-pr-review/clones/<host>/<owner>/<repo>`: a bare clone, made on the
   first run that needs it.

A remote matches when it names the host, owner and repo, whatever the remote's name; for a host with a port (GitHub
Enterprise at `ghe.local:8443`), an `https` remote must have that port, an `ssh` one any port (its own is the SSH
server's). `:443`, the `https` default, is the same as no port, in the host and in a remote: `ghe.local:443` is
`ghe.local`, in the clones map and the cache folder too. A path inside a clone (a subfolder, a linked worktree) stands
for that clone.

A clone can't be used when it is shallow or partial (git would fetch what is missing on demand, with credentials the
reviewer's git does not have) or sparse (its worktree would lack files), when it is inside another clone's working
tree, or when a folder it is in has a `.git` of any kind, even one git cannot read (a linked worktree whose clone is
gone or not mounted, a broken symlink): its `.reviews` folder would land in a checkout.

A cache clone is made by one run at a time (others wait for it), in a folder beside its place
(`<repo>~clone.<random>`), and renamed into place once complete. One there that is not a usable bare clone of the repo
is reported, with the `mv` command that moves it away, and left as it is.

### The review worktree and the private refs

The review worktree is `<clone>.reviews/<host>/<owner>/<repo>/<branch>/<N>`, next to the clone's real folder
(symlinks resolved), detached at the PR head, and reused (reset and cleaned) from round to round. `<branch>` is the
PR's head branch with anything but letters, digits, `.`, `_` and `-` made a `-`, at most 60 characters. A clone that
serves a repo and its fork keeps their PRs apart.

The run fetches the PR into `refs/pr-review/<host>/<owner>/<repo>/<N>/head` and `…/base`, and keeps each posted
round's commits as `…/<N>/round-<K>` and `…/<N>/round-<K>-base`, so a force-push leaves the next round incremental.
It changes nothing else in the clone: not its branches, remote-tracking refs, `HEAD`, index, stash, config or files.
Its git commands run with the clone's hooks, fsmonitor and automatic maintenance off.

`.reviews` and the cache folder are yours only (`0700`), and so are the folders and files the run makes in them: a
clone kept in a private folder gets no readable copy next to it. A worktree is reused only inside `.reviews`: a saved
one elsewhere (an earlier version made it next to a symlink to the clone, readable by others) is left as it is, with a
warning that says how to remove it. A folder in the way of a new worktree is never deleted.

A `<clone>.reviews` that is not the tool's folder (a symlink, someone else's folder, a checkout or a folder inside
one, or a folder in it that leads elsewhere) is refused, naming it, before anything is made or changed in it. A `.git`
of any kind counts as a checkout: in `.reviews`, in every folder above it (up to `/`: a clone anywhere under a `~` with
a `.git` is refused, `--fresh` still works), and in the folders on the way to a lock or worktree in it.

### The state folder

Each PR has one state folder, `<state>/<host>/<owner>/<repo>/<N>/`, where `<state>` is `$GH_PR_REVIEW_STATE` (a
relative path is taken from the folder the command runs in), else `${XDG_STATE_HOME:-~/.local/state}/gh-pr-review` (a
relative `XDG_STATE_HOME` is ignored, as the XDG spec says). `<host>`, here and in the PR's refs, review worktree and
clone lock, is the PR URL's host in lowercase, with its port but not `:443`: a run given
`https://ghe.local:443/o/r/pull/7` and one given `https://GHE.local/o/r/pull/7` share the PR's folder, lock, worktree
and round pins, while `ghe.local:8443` is another host. `gh` gets the host in this form too (it refuses a `--hostname`
with a port, `:443` included, and `ghe.local:8443` with it). Git fetches from the URL as given but without `:443` (git
asks `gh auth git-credential` for the host as the URL spells it, and gh has no login for `GHE.local:443`; it finds
`ghe.local`'s for `GHE.local`), and the links the run prints keep the URL as given. The PR's folder and its run
folders are readable by you only (`0700`), whatever the umask. It holds:

- `round-<K>/`: the files of the run that posted round K; `preview-<time>/`: an untracked `--no-post` run (when
  external job registration is skipped or unavailable); `run-<time>/`: a run that is still working, or that ended
  without posting (an error, exit 6). The run prints its folder.
- `preview-job-<id>/`: a publishable preview, created both by dashboard previews (`--no-post --preview-id <id>`) and by
  external CLI `--no-post` runs (which register a job in `<state>/jobs/` automatically), held in `run-job-<id>/` until
  generation finishes. Its `preview.json` freezes the body, review type, account, reviewed commits and previous round
  IDs so it can be read and posted with `P` from the dashboard's Jobs view. A successful post archives it as
  `round-<K>/`; a preview with a recorded posting attempt cannot be submitted again.
- `loop-check.md`: the last loop diagnosis that stopped a run (or `--check`)
- `shepherd/`: the shepherd's proposals and its runs (see [Shepherd](#shepherd))
- `lock/`: held while a review of the PR runs (see [Locks](#locks))
- `pr.json`: facts about the PR kept between runs: its clone, its review worktree and the commit the run made it at
  (`worktree_sha`), its head branch, and the `gh` account the run selected (`--user` or `GH_PR_REVIEW_USER`), if any:
  the login as given, a login of the PR's host

A run folder holds:

- `owner-prompt.md` and `approach.md`: the approach pass
- `prompt.md` and `review.md`: the code review (absent after a Rethink); `review-body.md` is the reply
  without its findings block, and `findings.json` the block itself
- `round.json`: the round record (see below); `posted.md`: the exact body posted
- `context/`: the PR description, the discussion and the inline review threads both passes read
- `repo/`: the checkout, with `--fresh` only
- `tripwire/`: the snapshots of the review worktree and its clone around each model call
- `warnings.txt`, when there is one: the run's warnings about its checkout, such as a dirty review worktree it reset,
  or a change in the clone only (its refs, HEAD or stash) while the reviewer ran

`<state>/shepherd-log.jsonl` lists the shepherd's applied proposals.

The dashboard reads a saved preview with `gh pr-review preview <PR-URL> <id>`. It returns a JSON object with
`account`, `decision` (`comment`, `approve` or `request-changes`), `head` (the reviewed commit), `body` (the review
Markdown), and `revision` (a SHA-256 digest of the whole snapshot). After confirmation it passes `--post --revision
<revision> -u <login> -y`: the CLI verifies the revision, account, PR, merge base and round history before submitting
the saved review. This does not run the model again or write any follow-up issues.

Earlier versions wrote to `./pr-review-sessions/`; those folders are left alone.

A state folder that is the clone's lock or review worktree, holds it or is inside it
(`GH_PR_REVIEW_STATE=<clone>.reviews/.locks`) is refused before anything is made there: the lock would be in the PR's
folder, and cleaning the worktree would delete the PR's history. Existing folders are compared as folders, not by
their paths, so another spelling of one (`…/H/1` for `…/h/1` on a case-insensitive file system, macOS's default) is the
same folder, and a path is followed as the file system follows it (`<symlink>/..` is the folder above the one the
symlink leads to).

### Locks

A review holds two locks: the PR's, `<state>/<host>/<owner>/<repo>/<N>/lock/`, so a second review of the PR on this
machine is refused; and the clone's lock for the PR, `<clone>.reviews/.locks/<host>/<owner>/<repo>/<N>/`, so two runs
with different state folders never use the PR's refs and review worktree in one clone at the same time. `--fresh` takes
the PR's lock only. `--check` and `rounds` take none.

A lock is a folder with a `pid` file, which says who holds it, never its age: the run that creates the `pid` file
holds the lock (bash's noclobber, so one run even where `mkdir` is not exclusive, as with uutils coreutils on Ubuntu
26.04). An empty lock folder is no one's, and is taken; one without a `pid` file that holds other files is not a lock:
the run is refused, and it is left as it is. A lock whose run is gone (killed) is taken over, by one run at a time
(`lock.takeover/`, with its own `pid`, held for that moment only). Removing a lock (a release, a takeover) deletes its
`pid` file, then the folder only if it is then empty: nothing else in a lock folder is ever deleted. A release that
finds other files there leaves them, with a warning; a lock of a run that is gone that holds other files is not taken
over: the run is refused, naming it, and the other files are left. A lock or
`lock.takeover/` whose holder can't be established (a `pid` file that stays empty, or a takeover whose run is gone) is
never removed automatically: the run is refused, with the `rm -rf` command that removes it once you know no review of
the PR is running.

### `--clone` and `--fresh`

`--clone <path>` picks the clone, and skips the lookup. `--fresh` reviews in a throwaway depth-50 clone in the run
folder (`repo/`), as earlier versions did: no local clone, no `.reviews` worktree, no refs in your clones. When a PR
branched off more than 50 commits back, it deepens both histories by 200 once. The two don't go together.

### The config file

`${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json` is optional. A file that is not one JSON object is an error
that names it.

```json
{
  "roots": ["~/repos", "~/work"],
  "clones": {
    "github.com/owner/repo": "~/src/repo",
    "ghe.local:8443/team/app": "/Volumes/code/app"
  },
  "accounts": [{"user": "my-login"}, {"host": "ghe.example.com", "user": "me"}],
  "ignore": ["owner/repo", "dependabot-org/*", "github.com/owner/other#12"],
  "shepherd": {"max_prs_per_run": 5, "min_days_between_comments": 3, "nudge_after_days": 7},
  "follow_up_issues": {"off": ["owner/no-issues-here", "github.com/owner/repo#12"]},
  "hold": [
    {"pr": "github.com/owner/repo#813", "note": "after the storage migration", "since": "2026-12-04"}
  ],
  "lanes": [
    {"name": "Storage v2", "prs": ["github.com/owner/repo#823", "ghe.example.com/core/api#41"]},
    {"name": "Proxy", "prs": [], "hold": {"note": "after the Q1 freeze", "since": "2026-12-04"}}
  ]
}
```

`roots`: the folders the scan looks in, a list or one string; `[]` turns the scan off. `clones`: a clone per
`<host>/<owner>/<repo>`, compared in lowercase. A leading `~` is your home folder. `accounts` and `ignore` are for
[`status`](#status) and the shepherd; `shepherd` for [the shepherd](#shepherd); `follow_up_issues` for [the
follow-up issue](#the-follow-up-issue); `hold` and `lanes` for [On hold and
lanes](#on-hold-and-lanes), which `gh pr-review hold` and `lane`, and the dashboard, edit for you. `gh pr-review --doctor` prints the state folder, the config file and the roots.

### Cleaning up

```
gh pr-review gc [--dry-run] [-u <login>]
```

For each PR in the state folder with a `pr.json` (`<host>/<owner>/<repo>/<N>`, a repo whose name starts with a dot, such
as `.github`, included), `gc` asks GitHub the PR's state, with the `gh` account that `-u` names, else the one in
`pr.json`, else `GH_PR_REVIEW_USER`, else the active one, selected as a review run selects it: a login of the PR's host
(the `<host>` of its state folder), its token used for that host. A `pr.json` for a PR on another host than github.com
may hold a github.com login: one written before this rule, or one of a run given a bare PR number in a clone of a GitHub
Enterprise repo with `-u` or `GH_PR_REVIEW_USER` (a bare number selects a github.com login, saved as given). When `gh`
has no such login on the PR's host, the PR is skipped (`skipped: could not read its state: no gh login for '<login>' on
<host>`, after what `gh` said when it is something else, such as a config it can't read), as any PR whose state can't be
read: the other PRs are still done, and the exit status is 1. Log that login in on that host, or pass `-u` a login it
has (`-u` names the login for every PR). To review an Enterprise PR with `-u`, pass its full URL: the login saved is
then the Enterprise host's. An open PR is kept. For a merged or closed one, it takes the PR's lock, then the clone's
lock for the PR, and:

- removes the review worktree, only when it is clean: `git status`, with untracked and ignored files and submodule
  changes, prints nothing (with the fsmonitor and the untracked cache off, and each file's stat data checked in full,
  whatever `core.checkStat` and `core.trustctime` say); no file is flagged assume-unchanged or skip-worktree
  (`git status` does not look at those, nor at any file of a checkout made with `core.ignoreStat=true`); no folder
  below it has a `.git` but its own, at any depth, symlinks not followed, asked of the file system as git asks it (so
  `.GIT` on a case-insensitive volume counts too; `git status` never lists one, so a clone or worktree of yours
  checked out over files the PR tracks shows only there); the folder of each submodule that is not checked out is
  empty (`git status` does not look in it); no rebase, merge, cherry-pick, revert or bisect is in progress in it; and
  no commit is lost with it: removing a worktree deletes its `HEAD`, its `HEAD`'s reflog and its own refs
  (`refs/worktree/*`, `refs/bisect/*`, `refs/rewritten/*`) with their reflogs, so each commit those name must be in
  the history of what `gc` leaves: a ref of the clone that is not symbolic and not a PR's private ref
  (`refs/pr-review/`, any PR's: this `gc` deletes this PR's, a `gc` of another PR may be deleting theirs), the main
  worktree's `HEAD`, or the `HEAD` of a worktree outside `.reviews` (a review worktree's may be going too); unless the
  run checked it out there (a PR head: the one it made the worktree at, which it records in `pr.json` as
  `worktree_sha`, or one whose reflog entry the run labelled; a force-push may have dropped it from every ref). A
  worktree an earlier version made (its `pr.json` has no `worktree_sha`) is left, naming the commit IDs, unless every
  commit it was made or moved at is in such a ref. Anything else in it may not be the tool's (a change of yours, a
  file the repo ignores, another run's state folder, a checkout of yours, a commit made there), so such a worktree is
  left as it is, with a line that names the first entries, flagged files, `.git`, submodule folders or operation
  found, or every commit ID found (so you can keep them: `git branch <name> <id>`), and the command that removes it
  anyway (`git -C <clone> worktree remove --force <path>`); so is one that can't be searched for a `.git`, whose
  submodule folders can't be listed, or whose commits can't be read (a repository whose refs are in the reftable
  format, whose reflogs `gc` does not read). It is removed with `git worktree remove`, without `--force`, and only
  when it is also a worktree of the clone that git, run in it, agrees on, at
  `<clone>.reviews/<host>/<owner>/<repo>/<branch>/<N>` in a `.reviews` that is the tool's folder, with no `.git` on
  the way, holding neither the state folder nor the PR's folder. Otherwise it is left as it is, with a line that says
  why. A worktree whose folder was deleted outside git has that one registration removed, when its recorded path still
  leads where the run puts it, with no symlink and no `.git` on the way, and its git folder in the clone
  (`.git/worktrees/<id>`, which goes with the registration) has no operation in progress and names no commit that
  would be lost, as above (its `HEAD`, reflogs and own refs); otherwise it is left. A PR whose worktree is left keeps
  its refs and `pr.json`, so a later `gc` can finish. `gc` never runs `git worktree prune`, which would drop the
  registrations of your other worktrees whose folders are missing (on a volume that is not mounted).
- deletes the PR's refs, `refs/pr-review/<host>/<owner>/<repo>/<N>/*`, in one transaction. A symbolic ref there is
  deleted itself, never the branch it points at.
- removes the folders left empty in `.reviews` (with `rmdir`: never one that holds anything), `.reviews` itself when it
  is empty.

`gc` keeps the review history: the PR's state folder, with its run folders, `pr.json` and `loop-check.md`, stays. A
PR folder without a `pr.json` (a `--fresh` run writes none) is passed over, without asking GitHub. To delete a closed
PR's history, remove its folder, `<state>/<host>/<owner>/<repo>/<N>`, yourself, only while no review of it is running
(its `lock/` is not held). A folder without a `pr.json` (a PR reviewed with `--fresh` only, for which `gc` prints no
line) left nothing in a clone: it can go then. One with a `pr.json` only once `gc` has removed that PR's worktree and
refs (its line said `removed`, or `gc --dry-run` says `nothing to remove` for it): its `pr.json` names the clone and
the worktree, which a later `gc` needs to finish after a worktree was left or its clone was not there.

`--dry-run` prints what `gc` would do, and changes nothing. It makes the same checks, of the locks too, so for files
that do not change meanwhile it prints the lines and the exit code `gc` then gives, except for a failure of git or of a
removal it does not try (a folder emptied in `.reviews` that `rmdir` can't remove).

`gc` never changes your clone's branches, `HEAD`, index, stash, config or other worktrees, and it leaves cache clones
in place (other PRs of the repo use them; remove `${XDG_CACHE_HOME:-~/.cache}/gh-pr-review` yourself to drop them,
while no review runs). It only knows the clone named in each `pr.json`: refs and worktrees left in a clone a PR used
before are not found.

It prints one line per PR (kept, removed, skipped or failed, and why) and a total. A PR a review is running on (either
lock held), or whose clone is not there (deleted, or on a volume that is not mounted), is skipped. A folder of the state
folder that can't be read and searched while `gc` looks for PRs (the state folder itself, a `<host>`, `<owner>`,
`<repo>` or `<N>` folder) is not taken for an empty one: its line names it, and the folders beside it are still looked
at. A state folder that is not there holds no PR. `gc` exits with code 1 when a PR failed (something was left: a check
refused it, git failed, or `rmdir` could not remove a folder it emptied, other than for holding files), its state could
not be read (a `gh` error, no network, an unknown repo), or a folder could not be listed (even when no PR was found),
and 0 otherwise.

## Round history

Every review this tool posts on a PR is one round. Each round carries a hidden
record on GitHub, in an HTML comment right below the
`<!-- gh-pr-review generated -->` line: the round number, the commits reviewed,
the approach and "Ready to merge?" verdicts, and the findings (severity,
`file:line`, a short title, an ID such as `F4` that later rounds keep). The same
record is saved as `round.json`. New review and shepherd footers show the model
family and class when known (for example, `Prepared with AI assistance · GPT Astra`
or `Prepared with AI assistance · Claude Opus`). If only the family is known,
the footer shows just the family; if the family is unknown, it shows only
`Prepared with AI assistance`. The exact Pi model ID stays in the local run or
proposal record, not in the footer or GitHub's hidden review record. Previously
posted reviews are unchanged and their history remains readable.

The record on GitHub holds only what the
review already says: a title or path the posted review does not show is left
out of the marker, and the `--instructions` text and the prompts are never in
it. `round.json` in the run folder is not filtered: it keeps everything the
model returned, so inspect it before sharing it.

Not every review that looks generated is a round. Anyone who can comment on
a PR can post a review that starts with the `<!-- gh-pr-review generated -->`
line, and a round can stop the next one, so only trusted reviews count: those
whose author GitHub reports as an owner, member or collaborator of the repo
(the review's `author_association`), and your own, so your rounds count where
you are only a contributor. Everything that reads the history uses the same
rule (the loop check, `--check`, `rounds`, the re-read before posting, finding
IDs). Rounds by owners, members and collaborators are shared by everyone; a
contributor's own rounds count only for that contributor, so two contributors
(neither a member nor a collaborator) each count their own rounds and not the
other's, and their round numbers can differ. If the account running the tool
can't be read, the history can't be checked, and nothing runs. The reviews
left out are named once, for example
`ignored: 1 generated review by @x (not a member or collaborator of the repo)`.
GitHub can report a member of an organization whose membership is private as
a contributor, to a token that cannot see that membership: their rounds are
then left out. `--force-round` still runs a round the loop check would not.

`gh pr-review rounds <PR-URL | PR-number>` prints that history, one row per
round. Reviews posted before the records existed, and records without the full
counts the tool writes (a review too long for them, or a damaged marker), are
read back from their Markdown (`backfill`). Only the code review is read: the
text after the invisible `<!-- gh-pr-review:code-review -->` line the tool posts
before it, without the footer (a review posted before that line existed is read
whole). Severity headings count only in its Issues section, and a folded
`<details>` list ("Fixed since the last round") holds no open findings:

```
ROUND  DATE         COMMIT   +COMMITS  APPROACH      READY  CRIT  IMP  MINOR  LABEL     SOURCE
3      11-25 08:37  e55e68d  2         questionable  no     2     6    2      churning  backfill
4      11-25 09:14  09b6b7c  1         questionable  no     1     9    1      churning  backfill
next round: stop · churning · approach-stuck too-big · Settle the approach before the next round: …
```

The Markdown is the cross-check for the model's findings block: it is parsed
before the block is accepted, and a block that leaves out a blocker the Markdown
shows, or has one where it says none, is rejected. A Later item that can't be
Later (it is in what changed, Critical, or, in a full round, on a line the PR changes) is kept as a finding: the Markdown showing it in
its Later list instead of its severity section is no contradiction. The
Markdown is also the source when the block is rejected, and for a review
without a usable marker; when the rejected block had such an item, the
Markdown can't count it, so the round's blocker count is unknown. The reader
follows the format the tool asks the model for (the `### Issues` section with
severity headings, findings as list items, the folded Fixed and Later lists,
each `<details>` tag on its own line), and is best effort for other Markdown:
fences nested in longer fences, HTML before `</details>` on the same line,
headings nested in list items.

After an upgrade, a round read from a minimal marker (a review over 60,000
characters) written by an older version can number later findings differently,
if that version counted its findings differently.

`+COMMITS` counts the PR's commits whose commit date falls between the
previous round's review and this one's. It is a date window, not the commits
between the two reviewed heads: a commit pushed while a review runs can be
counted toward that review instead of the next one.

The label says whether the loop converges: `early` (fewer than 3 rounds),
`converging`, `ready`, `nit-loop` (a few Important findings that keep coming
back) or `churning`; `unknown` when a round's record has no blocking count and
its Markdown has no severity section to rebuild one from (never read as 0, so
never `ready`). `--json` prints the records and the decision; `-u <login>`
picks the gh account: a login of the PR URL's host (a github.com login for a bare
PR number).

### One PR as JSON

`gh pr-review show <PR> --json` prints what `rounds --json` prints, with the
records named `rounds` and two fields added to each, plus the PR's
description and review threads. It is what the terminal dashboard reads
([its design](docs/superpowers/specs/2026-11-26-review-dashboard-design.md)).
It only reads: no lock, no clone, no file written. Without `--json` it is a
usage error: `rounds` is the view for a person. `-u <login>` picks the account
as for `rounds`, a login of the PR URL's host: the dashboard passes the account
that listed the PR.

| Field | Holds |
| --- | --- |
| `schema` | `1` |
| `key` | `host/owner/repo#N`, the repository as GitHub spells it |
| `description` | the PR's body, or `null` |
| `rounds[]` | the records of `rounds --json`, oldest first, each with `body` and `commits_since` |
| `rounds[].body` | the review as GitHub has it, what reviewers see (never a `posted.md` from the state folder), without the lines that are only one of the tool's markers (`<!-- gh-pr-review … -->`: the generated header, the round marker, the code-review boundary), wherever they are |
| `rounds[].commits_since` | the commits from the previous round's head to this one's (GitHub's compare); `null` for round 1, and when it can't be told (a force-push made the heads diverge, a commit GitHub no longer has) |
| `decision`, `ignored` | as `rounds --json` has them |
| `threads[]` | `{path, line, state, author, comments, body}`: `state` is `open`, `outdated` or `resolved`; `author` and `body` are the first comment's, `comments` the count |

A PR with K rounds costs up to K + 6 GitHub calls (the account, the reviews,
the PR's size, three for the loop check, one GraphQL query for description and
threads, one compare per later round whose head moved), 4 without rounds. A
bare PR number adds one, `gh repo view` for the clone's repository: up to
K + 7, or 5 without rounds. Paginated lists take one call per page.

### The delta since the last round

`gh pr-review delta <PR-URL>` prints what changed on the PR since its last round, as git shows it: the dashboard's `d`
pages it. It reads only, on this machine: the PR's clone (`pr.json` names it) and the [private refs](#the-review-worktree-and-the-private-refs)
the runs keep there. The last round is the highest `K` with a `round-<K>` ref, the last round posted from this machine;
the head is the PR's `head` ref, as the last round or preview fetched it. Nothing is fetched, so commits pushed since
are not in it: a new round or preview fetches them. It shows the delta as round 2 and later review it (see
[Round 2 and later](#round-2-and-later)): a `git diff --stat` and a `git diff` from the round's head (from that head
merged onto the new base when the author merged the base in), or a `git range-diff` after a rebase. When it can't
narrow the delta to the PR's own changes (the PR's base changed, or the round's base is unknown), it prints a plain
diff of the two heads, and says so. Git writes nothing into the clone: the tree a merged-in base needs goes to a
temporary object folder, and the clone's diff drivers are not used (no text conversion, no external diff: a cached text
conversion would write a `refs/notes/textconv/*` ref into the clone), so the text is git's own. `--color` colors git's output. No clone, no round ref or no head ref: an error (exit 1)
that says which.

### A session in the review worktree

`gh pr-review session <PR-URL> -- <program> [<arg>...]` runs a program in the PR's review worktree (the one its
`pr.json` names): the dashboard's `a` (the agent), `w` (a shell) and `e` (the editor) run through it. It takes the
PR's lock and the clone's lock for the PR, as a review run does, checks the worktree under them (a worktree of the
clone, in `<clone>.reviews`), and holds them until the program ends: a round, a preview or `gc` of the PR started
meanwhile is refused ("another review of this PR is running"), and a session is refused while one runs. The program
runs as a child: the locks are released when it ends, however it ends. The terminal's ctrl+c and ctrl+\ end the
program, not the session, which cleans up after it. It exits with the program's status (128+N for a signal), and with
125 without running it when it can't start (no worktree, a lock held): the reason on stderr, or in the file
`--error-file` names (the dashboard shows it).

The worktree is the tool's: the next round or preview resets it (a forced checkout of the PR's head, then a clean), so
an edit made in a session does not stay there. Commit and push from your own clone.

## Status

```
gh pr-review status [--json | --md] [--all] [--stale-days <n>] [--mine | --reviewing] [-u <login>] [--refresh | --cached]
gh pr-review status --short
```

`gh pr-review status` lists the open PRs that involve you: those you authored, those where your review is requested,
and those you reviewed, each once. It takes no lock and makes no clone; it writes only its cache (below). A review
requested from a team you are in, and not from you, does not list the PR yet.

It reads its accounts: the config's `accounts` list in its order (`host` defaults to github.com), else every login that
`gh auth status --json hosts` lists, on every host, a login it lists twice on a host once (when gh lists none, or has no
`--json`, the active account). It reads three accounts at the same time, and each account's three searches at the same
time: at most nine requests at once. The accounts' order, not the one they are read in, decides the output's (their
errors, `--json`'s `accounts`) and breaks ties (below). Ctrl-C stops every request of the run before it exits.
`-u <login>` (or `GH_PR_REVIEW_USER`) reads that one account, on github.com or the host `GH_HOST` names. Each account
is read with its own token, and only on its host: the token `gh` stores for the login (`gh auth token --user`), or, for
a login whose token `gh auth status` says comes from the environment (its `tokenSource`: `GH_TOKEN`, `GITHUB_TOKEN`,
`GH_ENTERPRISE_TOKEN` or `GITHUB_ENTERPRISE_TOKEN`), that variable's token. A login that `-u` or the config's list names
is read with its stored token only, and `gh auth status` is not asked: one that only an environment token gives fails
(read it without `-u` or a config list). An account that fails is listed in `--json`'s `accounts` with its error; the
others are still read, and the exit status is 1.

`--mine` keeps the PRs you authored, `--reviewing` those where your review is requested or you reviewed. Each account
is filtered on its own roles: a PR you authored with one account and were asked to review with another is mine for the
first, reviewing for the second.

A PR that two accounts see is listed once, with the roles of each account that kept it, under the account whose turn
is the most yours: `me`, then `merge`, then `author`, then `others`, and the first account in the order above when
they tie. So a PR you authored with one account, and whose review was requested from another, is listed under the
reviewer, `me: review requested`, with both roles; `--mine` lists it under the author.

```
NEXT  PR                LABEL       ROUNDS  BLOCKING   APPROACH      SIZE       AGE  TITLE
now   acme/widgets#823  Early       2       9 7        questionable  3.2k 62f   1d   Rework the widget export…
      ↳ Run round 3 · too-big · restart of #813 (14 rounds, Churning)
hand  acme/api#530      Ready       3       …2 1 0     sound         210 6f     2d   Cache the audit log pages
      ↳ Find a reviewer
wait  acme/api#512      Converging  7       …1 1 0 1   sound         750 19f    4d   Paginate the audit log endpoint
      ↳ On noor-a: 1 open finding (round 7)
now   acme/widgets#813  Churning    14      …8 8 – 10  questionable  4.7k 66f   9d   Rework the widget export…
      ↳ Run round 15 · approach-stuck · too-big · superseded by #823

53 hidden: 41 bots · 12 stale  (--all shows them) · 3 review worktrees of merged or closed PRs: gh pr-review gc --dry-run says which it removes
```

NEXT is the stage of the PR's [next action](#the-next-action): `now` first, then `hand`, then `wait`, each by
Churning, Nit loop, Converging, Early, Ready and the rest, the newest update first inside a label; a superseded PR comes
last. PR is `owner/repo#N`, with the host before it for a host other than github.com. BLOCKING is the blocking count of
the last four rounds (`–` for a Rethink round, `?` when unknown). The `↳` line says the next action, then the flags. A PR with gh-pr-review rounds
gets the loop label of its rounds (the same rounds and label as `rounds`); one without gets `new` (no review yet) or
`in-review` (reviews by people only).

A PR is superseded by a newer one (created later) by the same author (in any case, never `ghost`, a deleted account) in
the same repo that has the same title (trimmed, in any case, as Unicode folds it: `Éditer` and `éditer`) or whose
description says it replaces it: `replaces`, `supersedes`, `restarts` or `restart of`, in any case and as a word of its
own, an optional `:`, then `#N` or the PR's URL (`https://<host>/<owner>/<repo>/pull/N`, any case, a path after the
number such as `/files` aside), the number a whole token: punctuation may follow it, not a letter or a digit. `fixes
#N`, `see #N`, `replaced #N`, `#20b2aa` (not #20), `.../pull/20b`, `owner/repo#N` or an issue URL do not count. This is
told among all the PRs read, the hidden ones and those that `--mine` or `--reviewing` leave out too. The old PR gets
`superseded_by` in `--json` (the newest of the PRs that supersede it) and the new one `restart_of` (the most recent of
the PRs it supersedes), each a PR key; the ↳ line says `superseded by #N` and `restart of #N (14 rounds, Churning)`, the
rounds and label of the old PR (`hidden` when it is not listed). Each keeps its own rounds and label: the old PR's loop
label still says how its rounds went, which its restart's line quotes, so `superseded_by` marks it rather than a
`superseded` label. It is listed last, whatever its next action and label.

`--md` prints the same rows, order and last line as a Markdown table, for a daily note or a chat message: the PR is a
link, the title is whole, and each character Markdown reads inline in it (`\` `` ` `` `*` `_` `[` `]` `<` `>` `!` `|`
`~` `&`, and a `#` at its start) has a backslash before it, so it shows as it is (`*literal*` is not emphasis, `[x](y)`
not a link); the ↳ line goes in the title's cell after a `<br>` (GitHub and Obsidian render it as a second line),
escaped the same way. It can't be used with `--json`.

```
| NEXT | PR | LABEL | ROUNDS | BLOCKING | APPROACH | SIZE | AGE | TITLE |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| now | [acme/widgets#823](https://github.com/acme/widgets/pull/823) | Early | 2 | 9 7 | questionable | 3.2k 62f | 1d | Rework the widget export<br>↳ Run round 3 · too-big · restart of #813 (14 rounds, Churning) |
```

Whose turn, the first rule that holds ("since the last push" is after the last commit's date; a gh-pr-review round is
a review, whoever posted it):

| Turn | When |
| --- | --- |
| `me` | your PR's checks fail |
| `merge` | the label is Ready and the PR is approved |
| `me` | your review is requested and you have not reviewed since the last push |
| `me` | your PR got a review or a comment from someone else, or a gh-pr-review round, since the last push |
| `author` | you reviewed since the last push, and your change request stands (a later comment leaves it, an approval or a dismissal ends it) or your round since the push left open blockers and is not Ready (a Ready round's open Important findings are follow-ups) |
| `others` | anything else: waiting on a requested reviewer, a draft, … |

For `me`, `--json` also includes `turn.event`, an opaque key the dashboard uses, with `next` (a NOW stage's action and
since) and the PR's `head` (its head commit, `headRefOid`, or `null`), to identify an unread turn: e.g. a push on a
standing review request changes the head. The turn
is what decides under which account a PR two accounts see is listed (above), and the shepherd reads it.

### The next action

Each PR also has a next action, `next` in `--json`: `{stage, action, text, since}`. The turn asks "did anything happen
after the last push?", and counts your own rounds; the next action says what should happen now, and who does it:

- `now`: your move, now.
- `hand`: your move too, a hand-off: find a reviewer, ask one again, mark a draft ready.
- `wait`: someone else's move.

`action` is a stable name (below), `text` what the table's `↳` line says, and `since` when the PR came to this stage,
as far as the data tells (the push, the round, the review, the review request), or `null`. On your PR, the first rule
that holds:

| Stage | Action | Text | When |
| --- | --- | --- | --- |
| `now` | `fix-checks` | Fix the checks | the checks fail |
| `hand` | `mark-ready` | Mark ready for review | the PR is approved, and a draft |
| `now` | `merge` | Merge | the PR is approved, and its checks pass (or it has none) |
| `wait` | `checks` | Checks running | the PR is approved, and its checks are pending |
| `now` | `answer` | Answer \<logins> | a person (not a bot) reviewed or commented since the last push |
| `now` | `threads` | Answer N threads | review threads wait on you: unresolved, not outdated, their last comment by a person other than you |
| `hand` | `ask-again` | Ask \<logins> to review again | a person's change request stands (their latest approval or change request; a dismissal ends it), and their review is not requested again |
| `now` | `rethink` | Rethink the approach (round N) | the last round reviewed the head and skipped the code review: the approach needs a rethink |
| `now` | `fix-findings` | Fix N findings (round N) | the last round reviewed the head, left open blockers, and the label is not Ready (`Read round N` when its count is unknown) |
| `now` | `loop-stop` | the loop check's suggestion | the last round did not review the head, the label is not Ready, and [the loop check](#loop-check) stops the next round |
| `now` | `round` | Run round N | the last round did not review the head, and the label is not Ready |
| `wait` | `review` | Waiting on \<logins> | reviews are requested from people or teams (a bot does not count) |
| `hand` | `mark-ready` | Mark ready for review | a draft, and the label is Ready |
| `now` | `draft` | Finish the draft | a draft |
| `hand` | `find-reviewer` | Find a reviewer | anything else: no review requested, nothing to fix |

Your own rounds are not activity: a round you posted after your push is not "someone reviewed", it is read by the round
rules. A round reviewed the head when its `head_sha` is the PR's head commit: a push that lands while a round runs is not
reviewed by it, though the round posts after it (without either SHA, when it was posted after the last push). `since`
is never before the PR was opened. When a reply in a review thread that `status` did not read (it reads a thread's
last 10) may have lifted the loop check's stop, it says `Run round N (the loop check may stop it: --check says)`. On
another's PR, you reviewed the head when a review of yours is on its commit (a review on another commit did not, though
it came after the push); without the commit, when the review is a round of yours, when that round reviewed the head
(not a push that landed while it ran); else when it came after the last push:

| Stage | Action | Text | When |
| --- | --- | --- | --- |
| `now` | `review` | Review (or Review again) | your review is requested, and you have not reviewed since the last push, or it was requested again after your last review of the current head |
| `now` | `review-again` | Review again | you have not reviewed since the last push, and your change request stands, or your last round left open blockers and is not Ready |
| `now` | `review-again` | Review again | you reviewed an earlier commit (a comment, an approval, a Ready round, a reply in a thread) and have not reviewed since the last push: a push asks for another look, whether or not the author asks again |
| `now` | `threads` | Answer N threads | review threads you started wait on you |
| `wait` | `author` | On \<author>: you asked for changes | your change request stands |
| `wait` | `author` | On \<author>: N open findings (round N) | your last round reviewed the head, left open blockers and is not Ready |
| `wait` | `author-merge` | \<author> to merge | the PR is approved |
| `wait` | `review` | Waiting on \<logins> | reviews are requested from others |
| `wait` | `others` | Waiting on others | anything else |

PRs by bots, PRs without an update for `--stale-days` days (default 30) and the PRs the config's `ignore` list names
are hidden and counted on the last line; `--all` lists them, an ignored one with the flag `ignored`. A PR [on
hold](#on-hold-and-lanes) is never hidden as stale: it is listed last, NEXT says `hold`, its `↳` line says `on hold`
(with its note, and `with its lane` when its lane is held), and `--short` leaves it out; an ignored one is still hidden.
A PR's `↳` line also names its lane. `--json` gives each PR its `hold` (`{note, since, lane}`, `lane` the lane's name
when the PR is held because its lane is, else `null`; `null` when not held) and `lane` (its lane's name or `null`), and
the whole status the `lanes` (`[{name, hold}]`, in the config's order, the empty ones too). An `ignore` entry
is `owner/repo`, `owner/*` or `owner/repo#N`, with `host/` before it for one host only (without it, any host), compared
in lowercase. The dashboard's `:mute-stale` adds the stale PRs you pick to it in one go
([dash/README.md](dash/README.md#actions-on-a-pr)).

The last line also counts the review worktrees of merged or closed PRs, the ones [`gc`](#cleaning-up) looks at: the PR
folders in the state folder whose `pr.json` names a review worktree that is still there, and whose PR is merged or
closed (`gc_candidates` in `--json`). It does not say which ones `gc` removes: `gc` decides that, and leaves a dirty
worktree or one whose PR a run holds the lock of; `gh pr-review gc --dry-run` lists them. A PR an account listed as open
is not asked about; the others are asked in one GraphQL query per host, with the host's first account of this run that
read it, with that account's own token, and the ones it can't read (`NOT_FOUND` or `FORBIDDEN` on that PR: a private
repo of another account) again with the next; the ones read stand. No other credential is used: a host that no account
of this run read (a former Enterprise host, or one `-u` left out) is not asked at all, nor is one with a port other than
https's (`gh` can't address it); its PRs can't be counted, and `gc_candidates` is `null`, with a warning that names the
host. A PR that no account of this run can read may be merged or closed: `gc_candidates` is `null`, with a warning that
names it, rather than a count that may be short. The state folder counts the same however it is spelled (a link to it, a
trailing slash), and links in it are followed, as `gc` follows them; without one, the count is 0. When the state folder
is there but can't be searched, a `pr.json` can't be read or is not one JSON object (the warning names it), or a query
fails as a whole (no data, or an error on no one PR, such as a rate limit), `gc_candidates` is `null`, with a warning on
stderr; the accounts stay `ok`.

`--json` prints the whole model, for scripts and the dashboard: its fields are described in [the dashboard's
design](docs/superpowers/specs/2026-11-26-review-dashboard-design.md#the-json-it-reads). Calls: one `gh auth status`
(none with the config's `accounts` or `-u`, which use stored tokens only; it checks each login with GitHub); then,
per account, one search per role, and for the PRs it reads (not those [the cache](#the-cache) still holds): one query
per 20 PRs (with each review thread's first comment's author and its last 10 comments, and the last 20 review
requests' times, for the next action), one more per PR with over 100 reviews, and one per 100 older comments when a PR has over 100 and the
answer depends on the older ones (whether someone commented on your PR since
your last push, or lifted a loop-check stop since the last round); then, for `gc_candidates`, per host with review
worktrees of PRs not listed open, one query per account until all are read (and one `gh auth token` for each stored
login asked). A PR two accounts see is read by both. If a call fails, or GitHub answers part of it with an error (a PR
the account can't read, or one gone since the search), it prints what it could read, marks the account `ok: false` with
the error, and exits 1, as it does when a role matches more PRs than a search can read (1,000). A PR merged or closed
since the search is left out.

### On hold and lanes

```
gh pr-review hold [--json]                       # the PRs and lanes on hold
gh pr-review hold <PR>... [--note <text>]        # put PRs on hold
gh pr-review unhold <PR>...
gh pr-review lane [--json]                       # the lanes, in order, with their PRs
gh pr-review lane set <lane> <PR>...             # move PRs to a lane, made (last) when missing
gh pr-review lane unset <PR>...                  # take PRs out of their lane
gh pr-review lane new <lane> | rename <lane> <name> | delete <lane> | move <lane> <position>
gh pr-review lane hold <lane> [--note <text>] | unhold <lane>
```

A PR **on hold** matters, but not now: `status` keeps it listed, last, never hidden as stale, and the shepherd leaves
it; the dashboard lists it in ON HOLD, last, and `H` there puts a PR on hold or takes it off; its lane view (`v`) lists
the lanes in their order, `L` (or a drag with the mouse) moves a PR to one and `:lanes` renames, deletes and reorders them ([dash/README.md](dash/README.md#screen)). To hide a PR, mute it (the config's `ignore`). `--note`
says why; a new note replaces a held PR's. A **lane** groups PRs as you choose, a project or a feature, from any
repository; a PR is in one lane at most, so `lane set` moves it out of the one it was in. Lanes keep your order
(`lane move`, 1 the first); `lane delete` leaves its PRs in no lane. A **held lane** holds every PR in it, and the ones
added later; taking it off hold leaves a PR held on its own still held.

A PR is its URL, its key as `status` prints it (`host/owner/repo#N`), or a number inside a clone (`gh repo view` reads
its repository); it is stored as its key, compared in any case, and a URL or a key needs no GitHub call. A lane is its
name, in any case. Each command makes one edit and prints a line per PR or lane it touched (`On hold:
github.com/acme/widgets#813`, `github.com/acme/widgets#813: Storage → Proxy`, `Already on hold: …`). It exits 0 whether
it changed anything or not, 1 when the config can't be read or written or a lane is missing, and 2 on a usage error.
Without a PR, `hold` and `lane` list what the config has, `--json` as JSON.

They live in the config's `hold` and `lanes` ([The config file](#the-config-file)): `hold`, a list of `{"pr": <key>,
"note": <text>, "since": <day>}`; `lanes`, a list of `{"name": <name>, "prs": [<key>, …], "hold": {"note": <text>,
"since": <day>}}` (`note`, `since` and a lane's `hold` optional). A PR two lanes list, by hand, is in the first, and
`status` warns. The edits are the dashboard's binary's (`gh-pr-review-dash config-edit`, which installs as `gh pr-review
dash` does when it is missing or of another version): one implementation, the dashboard's too, under the lock the
dashboard takes on the file, changes only `hold` or `lanes` and leaves the rest of the file byte for byte. A changed
list is written whole, one entry per line, each entry's other keys kept. The listings read the config with `jq`, without
the binary.

### The cache

Each run keeps its result in the state folder, in `status-cache.json` (readable by you only, written whole or not at
all: a temporary file next to it, then renamed; it holds no token, only where each account's token came from). The next
run still searches, and the search gives each PR's `updatedAt` and its checks: it reads again only the PRs that are new,
whose `updatedAt` moved (a push, a review, a comment, a review request, an edit move it), that it read over an hour
ago, for what may change without moving it (a resolved review thread), or that it read before the last round posted
from here (the PR's highest `round-K` folder in the state folder, which a run gets once its review is posted): GitHub's
search gives a PR's new `updatedAt` only once it has indexed the change, a minute or more after the round, and the
round shows at once all the same. Not for a round whose number a folder already has (an earlier review of that number
no longer counts, so the next post reuses it, and its run keeps its `run-*` name): that one shows once the search has
indexed it, or with `--refresh`. A check that finishes does not move `updatedAt`:
the checks come from the search, so they are current. A PR that more than one search finds (author and reviewed, say) is
read again when they saw it with a different `updatedAt`, or with different checks (another last commit, or another
state): the searches run at the same time, and none of them is known to be the latest. A PR's rounds are worked out
again only when its reviews changed.
A PR GitHub answered with an error (a field it could not give) is listed, and read again by the next run.
Hidden-as-stale, ages and the review worktrees are worked out on every run, and `gc_candidates` asked again. So a run
with nothing new makes the `gh auth status` call and the searches only. A cache that can't be read (not JSON, or an
account or PR entry of another shape), or that another version of gh-pr-review wrote (another format, or other code),
is ignored with a warning, and every PR read.

- `--refresh` reads every PR again, and rewrites the cache.
- `--cached` prints the last result, as a table or `--json`, with `--all`, `--mine`, `--reviewing` and `--stale-days`
  applied, without a `gh` call: `generated_at` is when it was read, and the table's last line says `cached, from
  <time>`. With no cache, one that can't be read or one from another version of gh-pr-review (another format, or other
  code: this version's rules over that version's rounds would print what neither would), it fails (exit 1), and says to
  run `gh pr-review status`. It prints the accounts the last run read: `-u` and `--refresh` can't be used with it.
- `--short` prints one line from the last run, for a shell prompt or a status bar: `⚑` the PRs whose next action is
  yours now (`now`, merging aside), `✓` your PRs to merge (`merge`; a count of 0 is left out), and `✗` when an account failed, such as `⚑4 ✓1`: the counts of
  `gh pr-review status` without options, whatever options the run had (`--all`, a role, `--stale-days`). The run writes
  that line as the cache's first line, in the same file (`{"short":"⚑4 ✓1",`), so `--short` and `--cached` always
  describe the same run. It reads that line only and loads nothing else (about 15 ms), and prints nothing when there is
  no cache. It prints the line of a cache from another version too: that version worked it out whole.

### In a shell prompt or a status bar

Call the script itself, not `gh pr-review` (`gh` adds its own start-up): `status --short` takes about 15 ms, so a
prompt can run it each time. Keep the cache current with a run now and then, such as `gh pr-review status >/dev/null`
from cron, or the dashboard's refresh. Each recipe prints nothing when gh-pr-review is not installed or has no cache
yet.

Bash or zsh, the counts and a space before the prompt:

```sh
# ~/.bashrc or ~/.zshrc
pr_review_short() {
	local s=~/.local/share/gh/extensions/gh-pr-review/gh-pr-review line
	[[ -x $s ]] && line=$("$s" status --short) && [[ -n $line ]] && printf '%s ' "$line"
}
[ -n "${ZSH_VERSION:-}" ] && setopt prompt_subst
PS1='$(pr_review_short)'$PS1
```

[Starship](https://starship.rs), a custom module (add `${custom.pr_review}` to `format` if yours lists the modules):

```toml
# ~/.config/starship.toml
[custom.pr_review]
command = "~/.local/share/gh/extensions/gh-pr-review/gh-pr-review status --short"
when = "test -x ~/.local/share/gh/extensions/gh-pr-review/gh-pr-review"
shell = ["sh"]
format = "([$output]($style) )"
```

tmux, on the right of the status line, read again every minute:

```
# ~/.tmux.conf
set -g status-interval 60
set -g status-right '#(s=~/.local/share/gh/extensions/gh-pr-review/gh-pr-review; [ -x "$s" ] && "$s" status --short) %H:%M'
```

### Polling for changes

```
gh pr-review poll [--since <etags>] [--timeout <seconds>] [-u <login>]
```

Whether anything happened on your PRs since the last poll, without reading them: one call per account, all at once,
to GitHub's notifications, the ones the account takes part in (`participating=true`): a
review request, a mention, a review or a comment on its PR or on a thread it commented on, read or not, the newest one
(`notifications?all=true&participating=true&per_page=1`). New activity on such a thread makes it the newest, so the
answer's ETag changes; the CI runs of watched repositories don't count. `--since` gives the ETags the last poll printed
(`If-None-Match`): while nothing changed GitHub answers `304 Not Modified`, which does not count against the rate
limit. It prints one line of JSON:

```json
{"schema": 1, "changed": true, "interval": 60,
 "etags": {"github.com me": "\"94df…\"", "ghe.example.com gm": "\"0be1…\""},
 "accounts": [{"host": "github.com", "user": "me", "ok": true, "changed": true, "error": null},
              {"host": "ghe.example.com", "user": "gm", "ok": true, "changed": false, "error": null}]}
```

The accounts are `-u`'s, else the config's `accounts` list (an empty one is no list), else the last `status` run's
(its cache's accounts, with where each token came from: no call to tell them, and `gh auth token` reads a stored token
locally), else the ones `gh auth status` lists, as `status` reads them; only the last asks GitHub, to check each login,
so an idle poll costs the 304s alone once `status` has run (the dashboard runs it at start). An environment token
(`GH_TOKEN`, `GH_ENTERPRISE_TOKEN`, …) or gh's own goes to an account's host only where the current context sends it:
github.com for `GH_TOKEN`, `GITHUB_TOKEN` and gh's own, the host `GH_HOST` names, or a host the current gh config
has a login for (`gh config get --host <host> user`: a token the keyring keeps from another `GH_CONFIG_DIR` does not
count). An account the last `status` run read in another context (`GH_CONFIG_DIR`, `GH_HOST` and `GH_ENTERPRISE_TOKEN`
changed since) is an error until `status` reads the accounts again, and gets no token. Listing the accounts (`gh auth status`, without a cache)
and polling them each have a deadline of `--timeout` seconds (default 20): an account that has not answered by then,
token lookup included, is stopped, with whatever it started (which `ps` tells; without it, the poll alone is stopped,
with a warning), and is an error of its own; the others' answers stand. Accounts that can't be listed in time fail the
poll; a listing that fails (a bad `accounts` in the config) says why at once.

`changed` when an account's answer has another ETag than the one `--since` gave it; the first poll (no `--since`, or
no ETag for the account) only takes the ETags in. `interval` is the longest `X-Poll-Interval` the accounts' answers
gave (seconds GitHub asks to wait before the next poll; 60 when none did). `etags` is the next poll's `--since`, by
`<host> <login>` (the host as `status` keys it, the login in lowercase; an empty login for the active account when gh
lists none). An account that fails (an expired token, a fine-grained token, which can't read notifications, no answer)
has `ok: false` and gh's words in `error`, keeps the ETag it was given, and makes the exit status 1; the others are
read. An account `--since` has an ETag for and this run does not read (no longer in the config, the cache or `gh auth
status`: logged out, or a login that could not be read) keeps its ETag, and is listed with `ok: false` and the error
`not among the accounts read now`, exit 1, unless `-u` names the one account the run reads. It takes no lock and writes
nothing. Your own actions (a push, a round you post) make no notification: the
dashboard reads the status again after its own jobs, and every `dash.refresh_minutes` anyway. JSON is its only
output: the dashboard runs it (see [dash/README.md](dash/README.md#usage)).

## Round 2 and later

From the second round, the reviewer builds on the last code review instead of
starting over:

1. **Earlier findings are re-checked by ID.** Each one comes back `fixed`,
   `open` (a fix attempt that did not work stays open) or `declined` (only with
   a reason from the PR discussion, quoted; without one it stays open). The
   findings that round fixed are listed too: one that comes back keeps its ID
   and is `regressed`. One the reviewer forgets is kept `open` and marked as
   not re-checked: nothing disappears silently.
2. **What changed since that round is reviewed in full**, at every severity:
   `git diff <previous head>..<head>`, or `git range-diff` when the author
   rebased.
3. **Outside what changed, only Critical findings are raised.** Important and
   Minor issues there go to a folded **Later** list. Later items don't block
   the PR, and go to its [follow-up issue](#the-follow-up-issue). A Critical
   finding, or one in what changed, is never Later. One there on a line the PR
   changes (earlier rounds missed it) is Later too, of origin `introduced`:
   blocking on it would start the loop this rule stops.
4. **What earlier rounds deferred stays deferred.** The reviewer gets every
   earlier Later item and the follow-up issue that holds them, and raises one
   again only when the PR now makes it worse.

Rules 3 and 4 hold in a full round too, through the origin of each finding (see
above): a reachable or pre-existing Important or Minor problem is Later in any
round.

The owner pass starts from its previous verdict, and keeps it in one line
unless the changes or the discussion change it. After a Rethink it judges
afresh.

The posted review opens with a progress line counted from the round record,
not from the model's text:

```
### Round 3 · since round 2
4 fixed · 2 still open · 3 new (1 in the new commits) · open critical: 1 (was 2) · open important: 4 (was 4) · loop: converging
```

Open Critical and Important findings are counted apart: only a Critical one
blocks the PR, and an Important one is a follow-up. (Reviews posted before
said `open blocking: 5`, the two together; the tool still reads that.)

Fixed findings and the Later list follow the open ones, folded. "Ready to
merge? Yes" (or "Yes with fixes") with a Critical finding still open posts as
a comment: the record wins. Open Important and Minor findings do not stop an
approval: they are its follow-ups.

A later round read back from its Markdown (no marker, or one without the full
counts) takes its open Critical and Important count from the progress line: its Markdown
leaves out the findings it carried without re-checking them. The IDs in its
Fixed list are never open, and every ID it shows, and every Later item, keeps
its number reserved.

When the comparison is not safe, the round is a full review, and it says why:
the previous head is gone (a force-push), the base branch was merged in with
conflicts, the PR's base changed (a retarget), the last round's base is unknown
(a review read back from its Markdown), git cannot list the changed files, or
the last round's record lost its findings to GitHub's size cap or could not be
built. A later round whose record could not be built still posts a minimal
marker that says so: read back, its blocker count is unknown, never 0. `--full` asks for one, for example after a
rewrite.

## The follow-up issue

A posted review with Later items files them in the PR's follow-up issue: one
issue per PR, opened by the first round that has one ("Follow-ups from the
review of #42: …"), and added to by the next rounds. Each item is a checkbox
with its ID, location, title, severity, origin and round:

```
- [ ] **L3** · `src/cache.ts:12` — Cache key ignores the tenant _(minor · pre-existing · round 2)_
```

The same answer that posts the review files them (`-y` too); the prompt says
so before it asks. The review then says where they went, under its progress
line:

```
**Follow-ups:** L3 is filed in #57: it does not block this PR.
```

The round's record keeps the issue and the IDs it filed (`follow_up`), and the
next round adds to it; its reviewer sees each earlier Later item as filed or
not filed. An issue is the PR's by a hidden marker in its body, so it is never opened
twice: the one the last record names, while it is open (whoever opened it:
the PR has one issue, not one per reviewer), else the newest open issue of the
account with the marker, else a new one. An item already in the issue (its
hidden key) is not added again, so a repeated run adds nothing. A closed issue is left alone: the next Later items open a new one.

The shepherd's `issue.follow-ups` opens the same issue: its draft starts with
the PR's marker and keys each item by its finding ID (`- [ ] **L3** · …`), so
a round's post finds it and adds to it. Approving it posts exactly what its
preview shows, a new issue: when the PR has a follow-up issue already (the one
its rounds recorded, whoever opened it), it posts nothing and says so. The
dashboard's round dialog says that posting files the Later items.

Only what the review shows is filed: an item's title and path as the round's
marker would publish them. A Later item whose title only the findings block
holds (it is never posted) is not filed, and the run says so. Each item is
keyed by its ID and a checksum of its path and title, so a review that was not
posted cannot make a different finding under the same ID look filed: it is
added, with a warning. An item listed under Later that the record keeps open
(a Critical, say) is named in the review as still open, by ID, severity and
location. A Later item whose block title words it otherwise than its bullet
is filed with the bullet's words, when that bullet shows its location and no
other item's.

When GitHub refuses (issues are off in the repository, say), the review is
posted all the same, without the link. To keep the Later items in the review
only, set `follow_up_issues` in [the config file](#the-config-file): `false`
everywhere, or `{"off": [...]}` for some, with the patterns of its `ignore`
list (`owner/repo`, `owner/*` or `owner/repo#N`, each with an optional host).

## Merge check

The first step of a review run, before the loop check, any clone or model call: one GraphQL read of the PR's merge
state (`mergeable`, `mergeStateStatus`, `canBeRebased`) and of the merge methods the repository allows.

| GitHub says | Means | The run |
| --- | --- | --- |
| `CONFLICTING`, or `DIRTY` | the merge commit can't be made | stops: notice |
| `BEHIND` | the head is out of date, and the base's protection requires an up-to-date branch (GitHub says `BEHIND` only then) | stops: notice |
| rebase is the only merge method allowed, and `canBeRebased` is false | the merge is clean, but the one way to merge fails | stops: notice |
| merged or closed | nothing to merge | stops, no notice |
| `BLOCKED` | branch protection: most often the approving review still required (the one this tool writes), or required checks pending or failing, unresolved threads | reviews it |
| `CLEAN`, `UNSTABLE` (a check that is not required fails), `HAS_HOOKS` | can be merged | reviews it |
| `UNKNOWN` | GitHub computes it in the background, once asked | reads again after 2, 3 and 5 seconds; still unknown: reviews it, and says so |

A draft is reviewed (GitHub says `BLOCKED` for one): draft is the author's signal, not a state of the branch. A draft
with conflicts stops like any other PR. A read that fails reviews the PR, with a warning: the check saves tokens, it
never stands in the way of a review it can't judge.

A run that stops exits with code 8, with no run folder. The **notice** tells the PR's author what is wrong and what to
do (merge or rebase the base and resolve the conflicts; update the branch; rebase locally and force-push), as a PR
comment, not a review: it is no round, and it never lifts a loop-check stop. It starts with a hidden marker that names
the head commit and the reason, `<!-- gh-pr-review:merge-gate head=<sha> reason=conflicts -->` (or `behind`, `rebase`),
and is posted once per head and reason: a run on the same commit finds its own notice and posts none (`The author was
already told`). A push, or another reason, gets a new one. The PR's comments are read for it before posting, every page,
and again under the PR's lock right before the post, so two runs never both post it. A read that fails twice, whole or
part way through, or that gives no list of comments, posts nothing: a notice already there can't be ruled out. Under
the lock the merge state is read again too: a confirmation can wait, and a notice whose text is no longer the one
confirmed (the PR fixed, closed, or stuck for another reason meanwhile) is not posted. No notice is posted with `--no-post` or
`--no-merge-notice`, on your own PR, or without `-y` when there is no terminal to ask on (in a terminal: `Post this
notice on the PR? [Y/n]`). The notice asks the author to ask for the review again once the PR can be merged: nothing
runs it by itself.

When the gate read the PR again after a wait and saw another head or base than the run read first (a push or a
retarget meanwhile), the run reads the PR again before the loop check.

`--skip-merge-check` reviews the PR all the same, for example after a merge. `--check` reads the merge state too and
posts nothing: it exits 8 when the PR can't be merged, and `--check --json` adds `merge`, `{verdict, reason, status,
mergeable, head, base, branch, author, notice, revision, told}` (`verdict`: `merge`, `stop`, `closed` or `unknown`;
`notice` and its `revision` for a stop that has one, on a PR not yours; `told`: `yes`, `no` or `unknown`), or `null`
when it could not be read or with `--skip-merge-check`.

```
gh pr-review notice <PR-URL | PR-number> [-u <login>] [-y] [--revision <revision>]
```

`notice` posts the notice alone, with no review: when GitHub can't merge the PR, it shows the notice and posts it after
a confirmation (`-y`: without one). With `--revision` (which needs `-y` and `-u`), only while the notice is that text,
the one `--check --json` gave: the dashboard shows it, then runs this; an empty `--revision` is refused. Exits 0 when
the notice is on the PR (posted, or there already), 7 when it is not the text shown or confirmed (nothing posted), 1
otherwise.

## Loop check

Before a round, the tool reads the PR's earlier rounds and decides whether
another one is worth running. It counts the blocking findings (Critical and
Important) of each round:

- **Ready:** the review said Yes (or Yes with fixes), no Critical finding
  is open, and the record did not override it: the rule that approves, so an
  approved PR with Important follow-ups is Ready, and `status` says merge (or
  names the review still required). A round that stores no override decision
  (one read back from its Markdown, or a marker without the field, as for
  rounds posted before this rule) is read with the old one: Ready only with no
  blocking finding open.
- **Converging:** the count drops (to 1 or less, or by 30% over two rounds).
  The round runs.
- **Nit loop** (3 or fewer, no Critical) or **Churning** (anything else) after
  the first 3 rounds: a warning. The round runs. Its posted review opens with
  the progress line (see above), which carries the loop label, and a
  suggested move under it:

  ```
  ### Round 4 · since round 3
  2 fixed · 6 still open · 4 new · open critical: 1 (was 1) · open important: 9 (was 7) · loop: churning
  **Next:** Split the PR: each part converges on its own
  ```

  Without a round record to count from, the review opens with the older
  one-line form instead: `**Loop:** Churning · blocking 9, 12, 8 · …`.
- **Two such rounds in a row:** the round stops before any clone or model
  call. In a terminal it asks first; with `-y` (scripts and agents) it exits
  with code 3. The suggested move comes from the history: settle the approach,
  split the PR, or file the rest as follow-ups: the PR is ready to approve.
- **No new commits** since the last round: nothing to review. In a terminal it
  asks "Run round K anyway?" (a second opinion on the same commit); with `-y` it
  exits with code 5. A round that only judged the approach (a Rethink) leaves
  the code unreviewed, so a `--skip-approach` run on that commit still runs.

A stop lifts when a person other than the PR author reviews or comments after
the last round. The author's own replies do not count, so a fix agent posting
as the author cannot lift its own stop. Comments without an identified user
(a deleted account, shown as `ghost`) do not count either. A reply in a review thread counts as a comment (`status`
reads the last 10 replies of each of a PR's first 100 threads). `--force-round` runs a round anyway,
without asking, and the record says so (`forced`).

Rounds are numbered in the order GitHub received them. Just before posting,
the tool reads the rounds again and compares them, by GitHub review ID, with
the rounds it started from: if someone posted one while this review ran (or a
round was deleted, or edited so it is no longer one), it says who, posts
nothing, keeps its `run-<time>` folder, and exits with code 6, in a terminal too:
run the review again to review on top of the rounds as they are now. If
the rounds can't be read again (one retry), it posts nothing either, keeps
the session, and exits with code 1. Two runs that post at the very same
moment both land; reading the history then gives the later one the next
round number and finding IDs.

The review is posted on the commit it read (the review API's `commit_id`), so
its round covers that commit only. If the PR moved while the review ran, the
review says so ("the PR moved to … during the review; this review covers …")
and is never an approval, even with `--decision approve`: it posts as a
comment. The new commits stay unreviewed, and `--check` runs on them.

Pinning the commit is guaranteed; detecting a push is not. The head is read
once more right before posting, but that read and the post are two separate
requests: a push that lands between them still leaves the review (an approval,
if that was the decision) on the old commit, without the note. GitHub shows
it as a review of an outdated commit. Teams that need a fresh approval after
every push should turn on "Dismiss stale pull request approvals when new
commits are pushed" in the branch protection rules (or rulesets).

If the post request fails, the review may still have landed (the answer can
be lost after GitHub took it). The tool then reads the reviews once and looks
for this run's review: one that was not there at the last read before the
post, by this account, on the reviewed commit, in the state the decision
gives (approved, changes requested, commented), with exactly the body it sent.
Exactly one such review: it reports it posted. None, several, or a failed
read: it says it could not confirm whether the review was posted, keeps the
record a preview, and exits with code 1. Another run's review on the same
commit, by the same account, does not count. Run
`gh pr-review rounds <PR>` before retrying, so the round is not posted twice.

The reviewer (pi) works read-only, in both passes (the approach and the code
review), in the review worktree. Its `git` is a wrapper that runs only the
commands that read (`show`, `diff`, `log`, `range-diff`, `status`, …) and
refuses the rest. Git hooks, credential helpers and prompts are disabled. pi
keeps its authenticated `gh` access (with `--user`, that account's token), so
the wrapper is a guard rail against mistakes, not credential isolation (the
[shepherd](#shepherd)'s drafting call has no tools and no token). A
snapshot of the review worktree (its HEAD, `git status`, its own refs and the
PR's `refs/pr-review/…` refs) and of the clone it belongs to (its refs, HEAD
and stash) is taken before and after each model call:

- A change in the review worktree, its refs or the PR's refs, or a new stash
  entry made in the review worktree (on its detached HEAD: the stash is shared
  with your clone), is the reviewer's: the run stops before posting, says what
  changed, keeps the session folder, and exits with code 4. The checkout is
  left as it is; a stash entry stays in your stash list.
- A change in your clone only (a commit, a branch, its HEAD, a stash entry on
  your branch) may be your own work while the review runs: the run warns,
  keeps the warning in the run folder's `warnings.txt`, and posts. A stash
  entry made in your clone while it is detached at the PR head itself can't
  be told from the reviewer's, and counts as the reviewer's.

With `--fresh`, the clone and the review worktree are the same throwaway
clone. A checkout the snapshot can't read (its HEAD, `git status` or stash
fails), or a snapshot that can't be saved in the session folder, stops the run
with code 4 too: a change would go unseen.

`gh pr-review <PR> --check` runs the checks alone and exits 0 (run), 3 (stop),
5 (no new commits) or 8 (GitHub can't merge the PR as it is: see [Merge check](#merge-check)); it posts nothing.
`--check --json` prints the decision as JSON for scripts, with the merge check's answer as `merge`.
`gh pr-review rounds <PR>` shows the same decision under the history.

| Exit code | Meaning |
| --- | --- |
| 0 | Done |
| 1 | Error |
| 3 | Stopped by the loop check |
| 4 | The reviewer changed the review checkout (its HEAD, its files, its refs or the PR's refs, or it stashed there), or it could not be read or its snapshot saved, so a change could not be seen; nothing posted, the session is kept |
| 5 | No new commits since the last round |
| 6 | History changed while the review ran (someone posted another round, or a round went away); nothing posted, the session is kept |
| 7 | `notice --revision` (as `shepherd approve` and `preview --post`): the text is not the one shown; nothing posted |
| 8 | GitHub can't merge the PR as it is (conflicts, behind a base that requires an up-to-date branch, can't be rebased where rebase is the only merge method) or it is closed or merged: no review ran, no run folder; a notice goes to the author when [allowed](#merge-check) |

## Shepherd

```
gh pr-review shepherd [--pr <PR-URL>] [--dry-run] [-u <login>] [--model <id>]
gh pr-review shepherd inbox [--json]
gh pr-review shepherd approve <id> [--revision <revision>] [-y] | edit <id> | reject <id> [--reason <text>]
```

The shepherd drafts the next move for the PRs whose loop needs one, and waits for you: nothing is posted before you
approve it. The model proposes; the code acts.

**Which PRs.** It runs `status --all` on every account (or `-u`'s) and looks at the PRs that are Churning, a Nit loop,
stopped by the loop check, Ready and waiting on someone else (not yours, no update for 3 days), or yours and waiting on
others (not a draft, no update for `shepherd.nudge_after_days` days, default 7: a nudge to the reviewers already on
it, read and drafted as the account that wrote the PR, whichever of your accounts listed it). Bots, the config's
`ignore` list, superseded PRs, Stale ones (no update for 30 days) and PRs [on hold](#on-hold-and-lanes) are left
out. A PR is skipped while its change
key (head commit, number of trusted gh-pr-review rounds as `gh pr-review rounds` counts them, latest human review,
status label) is the one of its last proposal, whatever became of that proposal: a rejected action is not proposed
again until the PR moves. A PR whose review is running (its lock held) is skipped before anything is read. Each PR is
read again before its model call (a dry run's too): one that is Stale by then, or your PR's nudge with activity since
the status was read, is skipped ("changed since the scan"). At most
`shepherd.max_prs_per_run` PRs (default 5), your turn first. `--pr` looks at one PR; `--dry-run` lists the PRs it
would look at, and why, with no model call and nothing written. The shepherd never writes the status cache.
Without `--pr`, a run and a dry run end with **Housekeeping**: the Stale PRs with your review requested, then your own,
each with its days since the last update (10 a list, then how many more), to mute from the dashboard or add to the
`ignore` list; the shepherd drafts nothing for them. They are in the same groups as the dashboard's `:mute-stale`: a
PR of yours that also asks your review is with yours. `shepherd inbox` counts them in one line, from the status cache
(none without a cache from this version: run `gh pr-review status`; a cache with an account not read is counted and
says so, "partial: <account> not read").

**One model call per PR**, with the model of your reviews (`--model`, else `GH_PR_REVIEW_MODEL`, else the default).
**The drafting model has no tools, no shell and no GitHub access**: everything it uses is in its prompt. pi runs with
the reviewer's flags (no context files, skills or extensions) and `--no-tools --no-mcp --no-approve` (no built-in,
extension or MCP tool, no project-local file; `GH_PR_REVIEW_PI_EXTENSION` is not loaded), in a private temporary folder
(never the review worktree), without `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN` or `GITHUB_ENTERPRISE_TOKEN`, and
with `GH_CONFIG_DIR` an empty private folder. Only the executor writes, and only after you approve. The prompt goes to
pi on its stdin and holds the status entry, every round record, the latest review, the discussion and review threads,
the loop diagnosis, the actions rejected in this state of the PR, and the action catalog. It is at most 200 KB: each
comment, review or thread is cut at 10,000 characters, the long inputs share what the rest leaves, and a cut one says so
(the whole files stay in the run folder). It answers one JSON object, which `jq` checks against the catalog: an unknown
action, a missing field, an empty text or a reviewer not already on the PR gives no proposal, and the error is printed
and kept in the run folder.

**What it can propose** (v1):

| Action | What approve does |
| --- | --- |
| `comment.loop-check` | A comment with the round trend, what is settled, and the one question to answer first |
| `comment.nudge` | A comment that reminds whoever's turn it is; it may re-request a review from people already on the PR |
| `issue.follow-ups` | A checklist issue in the PR's repo with the findings that can wait, then a comment on the PR that links it; nothing when the PR has a [follow-up issue](#the-follow-up-issue) already |
| `none` | Nothing: the reason only. Applied at once, nothing posted |

**What it can't do.** It never merges, pushes, approves, dismisses a review or closes anything: no code path does.
No shepherd comment within `shepherd.min_days_between_comments` days (default 3) of the last one on the PR, found by
its marker on GitHub when you approve. A nudge re-requests only reviewers who already reviewed or are requested.
`GH_PR_REVIEW_SHEPHERD=off` turns every shepherd command off.

**The inbox.** `shepherd inbox` lists the pending proposals of all PRs, newest first: id, PR, action and reason.
`--json` is for the dashboard and scripts:

```json
{"schema": 1, "generated_at": "2026-11-26T09:12:00Z",
 "proposals": [{"id": "skills-813-261126T091200", "key": "github.com/adobe/skills#813",
   "url": "https://github.com/adobe/skills/pull/813", "title": "…",
   "account": {"host": "github.com", "user": "me"}, "action": "comment.loop-check", "reason": "…",
   "created_at": "2026-11-26T09:12:00Z", "state": "pending", "model": "…", "reviewers": [], "issue_title": null,
   "risk": "low",
   "preview": [{"kind": "comment", "target": "github.com/adobe/skills#813",
     "body": "…\n\n---\n*Drafted by gh pr-review shepherd · Prepared with AI assistance · GPT Astra · approved by a person before posting*\n<!-- gh-pr-review shepherd id=skills-813-261126T091200 -->"}],
   "revision": "3f1c…(64 hex digits)",
   "md_path": "…/shepherd/20261126T091200Z-comment.loop-check.md", "json_path": "…"}]}
```

`risk` is the action's in the catalog (`lib/shepherd.jq`; `null` for one not in it). `preview` is what approving it
does, in order, each body exactly as it is posted, marker and footer included: `{"kind": "comment", "target": <PR
key>, "body"}`, `{"kind": "issue", "target": "<host>/<owner>/<repo>", "title", "body"}` or `{"kind":
"review-request", "target": <PR key>, "reviewers"}`. A follow-ups draft is the issue, then the PR comment that links
it, where `<issue URL>` stands for the issue's URL, not known before it is opened; `none` is `[]`. `revision` is the
SHA-256 (hex) of what approving posts, where and as whom: the compact JSON, keys sorted, of `{account, action, id,
posts: <preview>, pr: <key>}`. Both are `null` when the draft's text can't be read.

`status --json` counts each PR's pending proposals in `shepherd_pending`.

- `approve <id>` shows what it posts, where and as whom, and the exact text, then asks (`-y` doesn't; without a
  terminal it needs `-y`). Under the PR's lock it reads the PR again as the account that listed it: a PR that is no
  longer open, or whose change key moved (any of its four fields, the label by status's rules), makes the proposal stale
  and posts nothing (run the shepherd again); another account than the proposal's is refused. Every text carries
  `<!-- gh-pr-review shepherd id=<id> -->` and a footer; a text whose marker is already on the PR in a comment by that
  account (or a follow-up issue by it with its title and marker) is not posted again, so an approve that stopped
  half-way can be run again: it skips only that text and the interval between comments, and a nudge's reviewers are
  checked on the PR again just before the review request. Each applied action is a line of
  `<state>/shepherd-log.jsonl`. It posts the texts of the preview `inbox --json` shows, rendered by the same code
  under the lock. `--revision <revision>` posts only while the draft's revision is that one (an edit changes it):
  else it posts nothing, leaves the draft pending, says "the draft changed since it was shown" and **exits 7**, before
  any write or GitHub call. The dashboard approves with the revision of the text it showed.
- `edit <id>` opens the text in `$VISUAL`/`$EDITOR`; the marker and the footer are put back if you remove them.
- `reject <id> [--reason <text>]` keeps the proposal, rejected, with your reason.

A proposal is `<state>/<host>/<owner>/<repo>/<N>/shepherd/<time>-<action>.json` (0600) and, but for `none`, a `.md`
next to it. Use `preview[].body` in `shepherd inbox --json` to see the text that will be posted, including the current
footer. Older `.md` drafts may have the legacy footer; the preview and approval both replace it. The proposal's id
is `<repo>-<N>-<yymmdd>T<HHMMSS>`. Its state is pending, applied, rejected or stale; a new proposal for a PR makes
its older pending ones stale. Each model call keeps its prompt, context, reply and errors in `shepherd/run-<time>/`.

### Every weekday morning (macOS)

Not built in. A launchd job that runs the shepherd at 9:00 on weekdays and shows a notification,
`~/Library/LaunchAgents/com.example.gh-pr-review-shepherd.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.gh-pr-review-shepherd</string>
  <key>ProgramArguments</key><array>
    <string>/bin/zsh</string><string>-lc</string>
    <string>gh pr-review shepherd >~/Library/Logs/gh-pr-review-shepherd.log 2>&amp;1;
      n=$(gh pr-review shepherd inbox --json | jq '.proposals | length');
      t=$(gh pr-review status --short);
      osascript -e "display notification \"$t · $n proposals waiting\" with title \"gh pr-review\""</string>
  </array>
  <key>StartCalendarInterval</key><array>
    <dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
    <dict><key>Weekday</key><integer>2</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
    <dict><key>Weekday</key><integer>3</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
    <dict><key>Weekday</key><integer>4</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
    <dict><key>Weekday</key><integer>5</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
  </array>
</dict></plist>
```

Load it with `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.gh-pr-review-shepherd.plist`
(`bootout` with the same arguments removes it). `zsh -l` gives the job your `PATH`, so it finds `gh`, `jq` and `pi`.
It only drafts: `gh pr-review shepherd inbox` shows what waits for you.

## Troubleshooting

- **Empty review** — pi may have failed or timed out; retry with
  `--model github-copilot/gpt-5.5` (or any other model from `pi --no-extensions --list-models`).
- **`gh not authenticated`** — `gh auth login`. A run checks `gh`'s login on the PR URL's host by reading the account
  there (`gh api --hostname <host> user`) with the token the run uses: with `--user`, that login's, else the one `gh`
  reads for the host (an environment token's, or the stored login's), so another login's expired token on that host
  does not fail it. **`gh not authenticated on <host>`** — `gh auth login --hostname <host>`. The check needs the
  network, as `gh auth status` does.
- **Private repo clone fails** — export `GITHUB_TOKEN` with repo read access.
- **`Note: skipping <clone>: …`** — the lookup can't use that clone: a shallow clone (`git fetch --unshallow`), a
  partial or sparse one, one inside another clone's working tree, or one below a folder with a `.git`. It goes on to
  the next one, or the cache clone. Point `--clone` or the config's `clones` at a full clone to use another.
- **`… .reviews is not this tool's folder: …`** — something else is at `<clone>.reviews`: a symlink, someone
  else's folder, a checkout, or a folder with a `.git` on the way. Nothing was changed in it. Move it away, or pass
  `--fresh`.
- **`another review of this PR is running (pid …)`** — wait for it. A lock whose holder can't be established is
  refused with the `rm -rf -- <lock>` command that removes it: run it once you know no review of that PR is running.
- **Exit code 4** — the reviewer changed the review checkout (or it could not be checked): nothing was posted. The
  run says what changed, and its folder keeps the `tripwire/` snapshots. The next run resets the review worktree,
  with a warning when it was dirty.
- **Update the extension** — `gh extension upgrade pr-review`.

## Testing changes

See [Testing changes](docs/testing.md) for focused local checks and the full CI commands.

## Roadmap

A GitHub Action mode (`/pr-review` comment on any PR, plus opt-in
auto-review) is designed but not yet implemented — see
[docs/github-action.md](docs/github-action.md) for the investigation:
Copilot CLI in Actions, authentication routes, billing model, and the
planned deployment story.

## License

Apache-2.0
