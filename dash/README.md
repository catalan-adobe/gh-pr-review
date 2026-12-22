# gh-pr-review-dash

A terminal dashboard for [`gh pr-review`](../README.md). One screen lists every PR that involves you, grouped by
repository, each row with what to do next: its stage (NOW, HAND, WAIT) and the CLI's next action ("Fix 4 findings
(round 2)", "Find a reviewer"), or by lane (`v`, your own groups across repositories); the PRs you put on hold wait in
ON HOLD, last. `i` adds each PR's loop label and a
sparkline of blocking findings per round. A detail pane shows a PR's overview, rounds (with each review rendered as
Markdown), findings, threads and shepherd drafts.

It is a thin client: it reads `gh pr-review status --json` and `gh pr-review show <PR> --json` and computes nothing
about reviews itself. The design is in
[docs/superpowers/specs/2026-11-26-review-dashboard-design.md](../docs/superpowers/specs/2026-11-26-review-dashboard-design.md).

This is phase D3: on top of D1's read-only screens, `r` runs a review round and `p` previews one, as background jobs,
with a Jobs view, each job's log and a toast when one ends; `a` asks an agent about a PR, `w` opens a shell in its
review worktree, `d` pages the delta since the last round, `e` opens a finding in `$EDITOR`, `o` and `y` open and copy
its URL, and `x` mutes it, `:mute-stale` the stale PRs you pick (see [Actions on a PR](#actions-on-a-pr)); `m` sets the
rounds' model. D3 adds the shepherd:
`s` runs it on a PR, `I` shows its drafts, and `A`, `E` and `X` approve, edit and reject one (see
[The shepherd's drafts](#the-shepherds-drafts)). The repository view, with `H` (on hold), `z` (fold a group) and `i`,
and the lane view (`v`), with `L` (move a PR to a lane, or drag it with the mouse) and `:lanes` (rename, delete,
reorder), are in [Screen](#screen). It runs on Unix (macOS, Linux).

## Install

`gh pr-review dash` installs it: the first run, and the first run after a `gh extension upgrade` that changed it,
installs the version in `dash/Cargo.toml` of the extension's checkout, as `gh pr-review dash --install` does. That is
the prebuilt binary of the release `dash-v<version>` (macOS on Apple silicon and Intel, static Linux binaries for
x86_64 and aarch64), checked against the release's `SHA256SUMS`, else a build of the checkout's `dash/` with cargo
(`--install --from-source` skips the release). It goes in `${XDG_DATA_HOME:-~/.local/share}/gh-pr-review/bin/`. See
[the dashboard's binary](../README.md#the-dashboards-binary).

`gh pr-review dash [options]` runs it with `GH_PR_REVIEW_BIN` set to the `gh-pr-review` script that started it (unless
you set one), so the dashboard reads the same version of the CLI. `gh-pr-review-dash` also runs on its own.

Building it yourself needs Rust 1.88 or newer. From a clone of this repo:

```
cargo install --locked --path dash
GH_PR_REVIEW_DASH=~/.cargo/bin/gh-pr-review-dash gh pr-review dash   # or a debug build: dash/target/debug/…
```

`GH_PR_REVIEW_DASH` runs that binary as is, without the version check. Without it, a `gh-pr-review-dash` on `PATH` is
used only when there is no installed one and it is of the checkout's version.

### Releases

A release is cut by bumping `version` in `dash/Cargo.toml` (then `cargo check` updates `Cargo.lock`) in the PR that
changes the dashboard. CI's `dash-version` job fails a PR that changes `dash/src`, `dash/Cargo.lock` or
`dash/Cargo.toml` (other than its version) without a bump; a change to this README or the tests needs none. Once the
PR is merged, the `dash-release` workflow builds the four binaries and publishes them, with `SHA256SUMS`, as the
release `dash-v<version>` at the merged commit. For a version that already has its tag, it does nothing when the tag's
commit has the same build inputs, and fails when they differ ("dash-v<version> exists but was built from different
sources: bump dash/Cargo.toml"; `.github/dash-release-check.sh`): two PRs that bumped to the same version, each passing
against the same base, then both merged. The fix is a new PR with another bump. To catch that before the merge, we
recommend that branch protection on `main` requires the `dash-version` check with branches up to date before merging
(a repository setting). Release runs queue and run one at a time (`concurrency` with `queue: max`): a burst of
merges cancels none of them. Users get it with their next `gh extension upgrade` and `gh pr-review dash`. Until the
release is published (a few minutes), `gh pr-review dash` builds that version with cargo when it can, or starts the
one it had.

### `config-edit`

`gh-pr-review-dash config-edit <op> …` edits the config's `hold` and `lanes`, and is what `gh pr-review hold`, `unhold`
and `lane` run ([On hold and lanes](../README.md#on-hold-and-lanes)): one implementation (`src/organize.rs`) for them and
for the dashboard, under the lock the dashboard takes on the file, the rest of the file byte for byte. `config-edit
--help` lists its ops. It exits 0 done, 1 when the config can't be edited or a lane is missing, 2 on a usage error.

## Try it on fixtures

The dashboard can read JSON files instead of running the CLI, for development and demos:

```
cargo run -- --fixtures tests/fixtures            # from dash/
GH_PR_REVIEW_DASH_FIXTURES=tests/fixtures cargo run
cargo run -- --fixtures tests/fixtures/bad        # a schema 2 file: the error line
```

The fixtures are made up and anonymised, in the shapes the CLI prints: `status.json` is a `status --json --all`
view (so it lists a stale and an ignored PR), each `show/<key>.json` a `show <PR> --json`, `inbox.json` a
`shepherd inbox --json` (two drafts, with what approving each posts: its `preview`), and
`default-model.txt` what `gh pr-review --default-model` prints. `stale/status.json` (for the tests of `:mute-stale`) is
another `--all` view, with stale PRs of yours and stale review requests, ignored or not.

`--fixtures <dir>` reads `<dir>/status.json` and `<dir>/show/<key>.json`, where `<key>` is the PR key with every
character other than letters, digits, `.` and `-` replaced by `_` (`github.com/acme/widgets#813` →
`github.com_acme_widgets_813.json`). A PR without a `show` file shows an error in its detail, as a failed
`show` call would.

## Usage

```
gh-pr-review-dash [--fixtures <dir>] [--ascii] [--theme auto|dark|light]
```

| Option | Does |
| --- | --- |
| `--fixtures <dir>` | Read JSON files instead of running the CLI (also `GH_PR_REVIEW_DASH_FIXTURES`) |
| `--ascii` | ASCII symbols, sparklines and borders |
| `--theme <mode>` | `auto`, `dark` or `light`, over the config |

| Environment | Does |
| --- | --- |
| `GH_PR_REVIEW_BIN` | The CLI to run. Default `gh pr-review` (`gh pr-review dash` sets the script's path). A path to the script, or a command line |
| `NO_COLOR` | No colors. Symbols, bold and dim still carry the meaning |
| `XDG_CONFIG_HOME` | Where the config lives (below) |
| `GH_PR_REVIEW_STATE`, `XDG_STATE_HOME` | The CLI's state folder, which holds job files, agent briefs and the dashboard's read turns |
| `SHELL`, `EDITOR`, `PAGER` | What `w`, `e` and `d` run (default `/bin/sh`, `vi`, `less -R`) |

On start it paints `status --json --cached` at once (the last run's result; nothing when there is none yet), then runs
`status --json` in the background. It refreshes again every `dash.refresh_minutes` and on `R`, and, with
`dash.watch_notifications` (on by default), when GitHub's notifications change: it runs `gh pr-review poll` at start
and then as often as GitHub asks (`X-Poll-Interval`, a minute; never more often), each time with the ETags of the last
answer, and GitHub answers 304, which costs nothing, while nothing changed. A change (a review request, a mention, a
review or comment on your PR or on a thread you commented on) starts a refresh, or one more after the one running, and
another a minute later, for a PR that GitHub's search finds only once it has indexed the change (a new review
request). A poll that fails is said on the message line, and the next one waits `dash.refresh_minutes` (a minute at
least); an account that fails is said, and the others are still watched. Each is said once, until it changes (another
account fails, or all of them) or a poll succeeds. Your own pushes and rounds make no notification:
the refresh after a job and the periodic one cover them (a round posted from this machine shows in the refresh right
after it: `status` reads its PR again, see [the cache](../README.md#the-cache)). A PR's detail comes from `show <PR-URL>
--json -u <account>` once the selection rests on it, one `show` at a time (the PR selected when one ends is the next),
as the account that listed the PR (without `-u` when gh stores no login for it: an environment token's, which the active
account uses). A refresh keeps each detail on screen, and the reader's place in it, while it is read again (`⟳ updating`
by the tabs); when that fails it stays, marked `✗ stale`, with the error on the message line. A PR whose rounds a
refresh finds changed (a job's round, or anyone's) has its detail read in the background too, one at a time, in any view
and beside the selected PR's (which never waits for it): once you select it, its new round is in the Rounds tab, with no
wait (a `show` takes 10 s or more). A failed or invalid call shows an error line and keeps the last good data on screen.
Each call has a deadline (15 s for the cache, 180 s for `status`, 90 s for `show`): at the deadline, or when the
dashboard quits, it is stopped with every process it started. A `status` run that exits 1 because an account failed
still prints its JSON: the dashboard shows it, with the account marked `✗`. A file with another `"schema"` major version
is refused with a message that names both versions.

## Jobs

`r` runs a round on the selected PR, `p` a preview (`--no-post`). Each first runs the checks,
`gh pr-review <PR> --check --json` (as the PR's account, 90 s at most): the CLI's [merge check](../README.md#merge-check)
and loop check. It shows what they say in a dialog with the PR, the account the job runs as (on the PR's host), the
model (see below) and the exact command:

- **run** (or **warn**, with its reason): Start or Cancel.
- **stop** (exit 3): the diagnosis (label, blocking series, reason, suggested move) and Run anyway
  (`--force-round`), Ask an agent (`a`, as on the list: see [Actions on a PR](#actions-on-a-pr)) or Cancel, Cancel
  selected.
- **nothing new** (exit 5): no new commits since the last round; Run anyway (`--force-round`) or Cancel.
- **not mergeable** (exit 8): GitHub can't merge the PR as it is (conflicts, behind its base, …), and why. A round's
  dialog shows the notice for the PR's author, exactly as it would be posted, with **Post notice** (the default; no
  review runs: a `notice` job, `gh pr-review notice <PR> -u <account> -y --revision <revision>`, which posts that text
  only, and nothing if it changed since: exit 7), **Review anyway** (`--skip-merge-check`, and `--force-round` when the
  loop check stops it too) or Cancel. With no notice to post (the author was already told for this commit, your own
  PR, a closed or merged PR) or for a preview: Review anyway (Preview anyway) or Cancel, Cancel selected.

A round started from the dialog runs with `--no-merge-notice`: should GitHub find the PR can't be merged by the time it
runs, it stops (exit 8) without posting a notice nobody saw; `r` again shows it.
- A check that fails shows its error.

`enter` takes the selected button, `tab` moves, `y` takes the first, `esc` or `n` cancels. The buttons always show;
a dialog taller than the screen scrolls its text above them (`j`/`k`, the arrows, `space`, `G`), and Start (or Run
anyway) is taken only once every row of the text, the command included, has been drawn on screen: `G` shows the end at
once, but the rows it jumps over count only once they are drawn. A new text or terminal size counts again.

**Read a review before posting it.** Press `p` on the PR instead of `r`. The review is saved locally without posting
anything. When it's done, press `J`, select the finished preview, then press `P` to read it (`P` also works from that
job's log). The dialog shows the saved text, the PR, the account, the reviewed commit and the review type. `Enter`
defaults to Cancel; to post, read the whole review, then select **Post review**. This posts the saved text without
running the model again. Unlike `r`, it posts only the review; it does not write to a follow-up issue.

If the PR's head, target branch, merge base or review rounds changed, or it closed, the post is refused. An advance
of the target branch that leaves the merge base unchanged is fine. Generate a new preview to review a changed PR.
Previews from older dashboard versions are still readable in their logs, but can't be posted from Jobs. Keep a
finished preview in Jobs if you want to come back to it later. Once it posts, Jobs no longer offers `P` for it.

**The account.** The dialog names the account the round posts as, and its host: the login that listed the PR, which
the check and the job both get as `-u`, and which the CLI looks up on the PR's host. When gh stores no login of that
name there (an environment token's), `-u` can't name it, and without `-u` the round would post as whichever account gh
uses when it runs, which can be another one by then: the dialog says so ("no stored gh login for <login> on <host>:
the round could post as another account; run gh auth login --hostname <host>"), with only Close, and starts nothing.

A round job is one command: `gh pr-review <PR-URL> -y -u <login> [--model <id>] [--no-post] [--force-round]`. A dashboard
preview also passes `--preview-id <job-id>` so it can be read and posted later. `-y`
makes a loop-check stop exit 3 instead of asking. It runs as the account the dialog names, with the CLI's model unless
`dash.model` sets one. At most `dash.max_jobs` run at once, counted over every dashboard that shares the jobs folder;
more wait in a queue, first in first out. A PR has one job at a time: `r` or `p` on a PR whose job is queued or running
(in this dashboard or another) says so.

**The model.** A round runs with `dash.model` when it is set, the dashboard's default, passed as `--model`; else with
the CLI's, without `--model`: `GH_PR_REVIEW_MODEL`, else its built-in one, which `gh pr-review --default-model` prints
(run once at start, 15 s at most; with `--fixtures`, `default-model.txt`). The header shows it as `model <id>`, the
first thing it leaves out when the line is short, and not at all below 100 columns. The dialog shows it with where it
comes from: `Model <id> (dashboard default)` or `Model <id> (gh pr-review default)`. When `--default-model` fails, the
model shows as `gh pr-review default`, with the error on the message line.

`m` (`:model` in the palette) changes it: a one-line input with `dash.model` in it (empty when it is unset), checked as
it is typed: `<provider>/<model>`, a provider without `/`, spaces or a leading `-`, then a model without spaces (it may
hold `/`: `openrouter/anthropic/claude`). `enter` saves it in the config file, `esc` cancels, and an empty input removes
`dash.model`: the rounds use the CLI's default again, which the message line names. A worker writes the file, as for
`x` (only `dash.model` changes, `dash` is made when missing: see [The ignore list](#actions-on-a-pr)), and the
dashboard takes the new model once it is saved. `m` works in the `r`/`p` dialog too: the dialog then shows the new
model and its command, to be read again before Start (which waits for the save). There, the key is the first of
`set_model`'s that is one key and not one of the dialog's own (`y`, `n`, `a`, `j`, `k`, `h`, `l`, `G`, `space`, `esc`,
`enter`, the arrows…, which keep their meaning; `ctrl+y` is not `y`): the dialog shows that one, and a sequence
(`g m`) is neither shown nor taken there. `q` while the model is being saved quits once it is saved; when the save
fails, the dashboard stays, with the error on the message line. A job already queued or running keeps the command it
was started with, its model included.

**The jobs worker.** A thread of the dashboard owns the jobs folder and the jobs' processes: it starts the jobs, reads
their files every 200 ms, reads the open log, saves the records, verifies the processes and signals its own, and tells
the screen what changed. The keys and the drawing do no file or process work for jobs, so a slow or stalled disk slows
the jobs, not the dashboard.

**The inline launcher.** A job runs in a session of its own (`setsid`), with stdin from `/dev/null`, so it outlives
the dashboard and its terminal. Its wrapper waits at a gate (a pipe from the dashboard) before it runs the command:
the dashboard opens it once the job's record is saved, so that no job runs without a record the next dashboard reads.
A dashboard that dies before that (or can't save the record) closes the pipe, and the wrapper exits without running
anything. Its files are in `<state>/jobs/`, where `<state>` is the CLI's state folder
(`gh pr-review --doctor` prints it: `$GH_PR_REVIEW_STATE`, else `$XDG_STATE_HOME/gh-pr-review`, else
`~/.local/state/gh-pr-review`). The folder is 0700, the files 0600:

| File | Holds |
| --- | --- |
| `<id>.json` | the record, written whole (a temporary file renamed): `id`, `kind` (`round`, `preview`, `publish`, `notice` or `shepherd`), `pr` (the key), `url`, `account` and `login` (the `-u` login, the account the round posts as on the PR's host), `argv` (the command; `--instructions` values are redacted for external CLI runs), `source_preview` (the preview job ID, for a publish job), `started_at` (Unix seconds), `pid` and `pgid`, `proc_start` (when that process started, as `ps -o lstart` gives it), `stop_requested`, `notified` (its end was shown), plus optional `external` (started outside the dashboard) and `has_preview` (a publishable `preview.json` snapshot is saved under `<id>`) |
| `<id>.log` | stdout and stderr for dashboard-launched jobs; lightweight phase milestones and the session path for external CLI runs (so interactive terminal I/O is untouched) |
| `<id>.exit` | the exit code, written by the launcher's `sh` wrapper (or by the CLI on exit for external runs) through a temporary file and `mv` |
| `.lock` | the folder's lock (`flock`): a dashboard holds it while it reads the records, counts the running jobs and starts one |

**Runs started outside the dashboard.** A direct `gh pr-review <PR>` run (round or `--no-post` preview, when
`GH_PR_REVIEW_JOB_ID` and `--preview-id` are unset) writes its own `<id>.{json,log,exit}` files to `<state>/jobs/`
with `external: true` once it acquires the PR lock. The jobs worker discovers newly added records in `<state>/jobs/`
live (once per second), so external runs appear in the header, PR list, Overview and Jobs view, count toward
`dash.max_jobs` and the one-job-per-PR rule, and trigger a refresh and toast when they finish while the dashboard is
open. External `--no-post` runs save a publishable `preview.json` under `preview-job-<id>/` and set `has_preview: true`
so they can be reviewed and posted with `P` from Jobs. External runs that finished while the dashboard was closed
appear quietly in Jobs without startup toasts, and running external jobs alone do not trigger the `q` quit prompt.

**Its process.** A PID outlives its process and may name another one later. The record keeps the process's PID,
process group and start time, which tell a dashboard whether the job still runs: a record whose PID now names
another process is lost. Dashboard-launched jobs lead their own session (`pgid == pid`); external CLI runs keep their
caller's process group (`pgid != pid`) and are verified by `(pid, pgid, proc_start)`. Signals go only to a job that
this dashboard process started, through its wrapper, which it keeps as an unreaped child until the job is over: while
it does, the group's number can't name another group. A job started by another dashboard session is followed, its log,
state and toast, but `K` refuses it and names its process group: "This job was started by another dashboard session
(PID 4242, process group 4242); stop it with `kill -TERM -4242` if it's still yours". For an external CLI run, `K`
refuses it and tells you to stop it from the terminal that started it.

**Its end.** The worker reads the files. An `.exit` file ends the job; a job whose process is gone (or is another
process now) without one is lost (its wrapper was killed, or the machine restarted). Then it refreshes the status. A
posted round also refreshes that PR's detail when it is shown, without waiting for the status to finish. Overview and
Rounds then use the new round data even if the PR list has not caught up. No read of the detail on screen starts while
the Jobs, Log or Inbox view is open (a background read does: see above). If a detail read is already running, it
finishes before the next one. The posted-round toast still uses the status for its numbers. The toast shows above the
footer for a few seconds:

| Exit | State | Toast |
| --- | --- | --- |
| 0 | done | `Round 3 posted · #823 · blocking 5 (was 6) · converging`, from the status read after the round: the round posted while the job ran (by its time). When that is not one round (another reviewer's came after it, or none has a time), `Round posted · #823`. A preview: `Preview of #823 done · open Jobs to read or post` |
| 3 | stopped by the loop check | `Loop check stopped #813 · churning · see the diagnosis` |
| 5 | nothing to review | `#823 · no new commits since round 2` |
| 6 | failed: rounds changed | `#823 · the rounds changed while it ran · see the log` |
| 8 | not mergeable | `#823 · can't be merged as it is, not reviewed · see the log`: GitHub can't merge the PR as it is (conflicts, behind its base, closed, …), found by the round itself (it posts no notice: `--no-merge-notice`) |
| 0 (notice) | done | `Notice on #823: the author is told` (posted, or already there) |
| 7 (notice) | failed (exit 7) | `#823 · the notice changed since it was shown · nothing posted` |
| 1, 4, other | failed (exit N) | `Review of #823 failed · see the log` |
| | stopped (`K`) | `Stopped the round of #823` |
| | lost | `Lost the round of #823: it ended without an exit code · see the log` |

At most three toasts show at once; more wait their turn, and a record is marked `notified` when its toast shows.
`dash.notify` adds the terminal bell (`bell`) or a desktop notification through OSC 9 (`desktop`) to the toast.

**Progress.** The header counts the running and queued jobs, a PR's row is marked `⟳` before its stage while its
job runs (`◌` queued), and the detail's Overview has a Job line: the job, how long it has run, and its log's last line.

**The Jobs view** (`J`) lists running, queued and finished jobs: kind, PR, start, duration, state, and the log's last
line. `enter` opens a job's log full screen, following its end while it runs (`F` follow on or off, `G` the end,
`j`/`k` scroll); long lines wrap. `K` stops a running job, after a confirm: its process group gets SIGTERM, then
SIGKILL once the wrapper has recorded the end, or after 5 s; the wrapper outlives the SIGTERM to record how the command
ended. On a queued job, `K` asks to take it off the queue; if it started meanwhile, confirming does not stop it: the
dialog asks again. A log whose job goes from the list closes, saying why. `c` clears the finished jobs and deletes
their files, the record last; it names the jobs it could not clear, which stay listed.

**Quitting** with dashboard jobs running or queued asks first, then leaves running ones going (external CLI runs alone
do not block quitting); queued jobs do not start. A stop under way is finished first, SIGKILL included (5 s at most).
The next start reads the jobs folder: a dashboard job that ended meanwhile shows its toast then (once: its record keeps
`notified`), an external CLI run that ended while the dashboard was closed lists quietly in Jobs without a toast, a
running one is followed (`K` refuses it), and one whose process is gone without an exit code is lost. A stop asked for
whose process is still there is not resumed: that dashboard no longer owns the job.

With `--fixtures` there are no jobs, `H` saves no hold, and `L` and `:lanes` don't open (the list is read from files,
the config is left alone): the message line says so.

## Actions on a PR

The selected PR's keys, on the list and in the detail. `w`, `d` and `e` hand the terminal over to a program and take it
back when it exits. So does `a` where it opens no new tab: with `dash.launcher.type` `inline`, or `auto` in a terminal
that can't open one; else the agent opens in a new tab and the dashboard stays on screen (see [Where the agent
opens](#where-the-agent-opens)).

**Handing the terminal over.** The dashboard leaves its screen (the alternate screen, raw mode), runs the program in
the same terminal, waits for it, then restores its screen and draws it again, whole, with a line that says how the
program ended (`Back from the shell`, `… it exited with code 3`, `… signal 2 ended it`, `Could not run …`): also when
it fails, can't start, or is killed. The program inherits the terminal (stdin, stdout, stderr) and runs in a process
group of its own, which becomes the terminal's foreground group before it reads: the terminal's ctrl+c, ctrl+\ and
ctrl+z go to the program only, not to the dashboard nor to anything else in its group (a `tee` its output goes
through). When the program ends, the dashboard takes the terminal back, then sets the terminal modes it had before
the program (a program killed with echo or line editing off leaves no trace), then raw mode. ctrl+z stops the
program, and the dashboard with it, as the shell that started it sees: `fg` resumes both. A program that takes the
terminal for a group of its own (a shell with job control) and dies without giving it back: the dashboard takes it
back too. The thread that reads keys stops first, so every key typed meanwhile is the program's; when it does not stop
within a second, the program does not run, and the message line says so. The workers go on (refresh, `show`, the
jobs: they start, end and are recorded), and their news shows once the dashboard is back; nothing draws meanwhile.

**The review worktree.** `a`, `w` and `e` run in the PR's review worktree, the one `status --json` names (from the
PR's `pr.json`). A PR without one (never reviewed on this machine), or whose worktree is gone (`gc` removed it): a
dialog says so, and that `p` makes one (a preview posts nothing). They do not run in the PR's state folder instead:
it holds no code, and its files (the lock, the records, the runs) are the CLI's.

They run through `gh pr-review session <PR-URL> --error-file <file> -- <program>` ([the CLI's
README](../README.md#a-session-in-the-review-worktree)): it takes the PR's lock and the clone's lock for the PR, as a
round does, checks the worktree under them, and holds them until the program ends. A round, preview or `gc` of the PR
started meanwhile (by a job, or another terminal) is refused; a session is refused while one of them runs, and the
message line says why (in a new tab, `a`'s session says it there, without `--error-file`). The worktree is the tool's: the next round or preview resets it (a forced checkout and a
clean), so what you change there does not stay; commit and push from your own clone. `a` and `w` say so in a dialog
first (Open, or Cancel); after `e`, the message line says it. With `--fixtures` (no CLI) they run in the worktree
directly.

| Key | Does |
| --- | --- |
| `a` | Asks an agent what should happen next. `gh pr-review show <PR> --json -u <account>` (the account that listed the PR) gives the history; the dashboard writes a brief, `<state>/<host>/<owner>/<repo>/<N>/brief-<UTC time>.md` (0600; the folder 0700), then runs `dash.agent.command` in the review worktree: in a new tab of the terminal the dashboard runs in (herdr, tmux, WezTerm, iTerm2) when it can open one, else in the dashboard's terminal (see [Where the agent opens](#where-the-agent-opens)). A dialog shows while the brief is written; Cancel drops it. |
| `w` | `$SHELL` (else `/bin/sh`) in the review worktree. |
| `d` | The delta since the last round in `$PAGER` (else `less -R`), from `gh pr-review delta <PR-URL> --color` ([the CLI's README](../README.md#the-delta-since-the-last-round)): the diff (or range-diff after a rebase) from the last round's head to the PR's head, read from the refs the PR's clone keeps. It reads only, and fetches nothing: its head is the one the last round or preview fetched (a new one fetches the newest). Git's output goes as it is (bytes: a hunk of a Latin-1 file too) into a private file (0600, in the temporary folder), the pager's stdin, removed once the pager ends. No round, no clone or no round ref: a message. |
| `e` | The selected finding in `$EDITOR` (else `vi`) at its file and line, in the review worktree: `$EDITOR +<line> <file>` (the file's real path), through `sh -c` (an `$EDITOR` with options works). vi, vim, nvim, nano, emacs and micro take `+N`; for another editor (`code -g file:line`), set `$EDITOR` to a script that turns `+N file` into its form. From the Findings tab only (`3`, then `tab` and `j`/`k` select a finding; `enter` opens it too); a finding without a file, or whose path leaves the worktree (absolute, or with `..`), is not opened, nor one that is not a regular file beneath the worktree's real path once symlinks are resolved (a file or a folder on the way that is a symlink out of it): the editor would write elsewhere. |
| `o` | The PR in the browser: `open` (macOS) or `xdg-open`, away from the terminal. |
| `y` | Copies the PR's URL: OSC 52 to the terminal, and the first of `pbcopy`, `wl-copy`, `xclip -selection clipboard` on `PATH`. A toast says `Copied <url>`. |
| `H` | Puts the PR on hold: a one-line input for a note (optional; `enter` holds it, `esc` cancels), then the same edit as `gh pr-review hold <key> [--note <text>]` ([On hold and lanes](../README.md#on-hold-and-lanes)) on the config's `hold`, under the config's lock, the rest of the file byte for byte, then a refresh: it moves to ON HOLD. On a PR held by itself, `H` takes it off hold at once (`gh pr-review unhold`). On a PR held through its lane, a dialog says so, with the lane's note, and offers to take the lane off hold (`gh pr-review lane unhold`): every PR of the lane leaves ON HOLD, but one held on its own. A worker edits the file, as for `x`; the message line says what changed; a failed edit changes nothing. On a lane's header in the lane view (`v`), the same for the lane (`gh pr-review lane hold <lane> [--note <text>]`): its PRs move to ON HOLD; on a held lane's header there, `H` takes it off hold (`lane unhold`). A `q` meanwhile waits for the edit to be written; when it fails, the dashboard stays open, with the error. A hold doesn't change what is read (the unread dot follows the next action, held or not). |
| `L` | Moves the PR to a lane: a fuzzy picker of the config's lanes (type to match, `↑`/`↓`, `enter`; its own lane and a held one say so; the lanes as the picker opened with them, a refresh meanwhile changes neither the list nor what `enter` picks), then **No lane** (`gh pr-review lane unset <key>`) and **New lane…** (a name, the query to start with; `enter` makes it, last, and moves the PR there). A lane is the same edit as `gh pr-review lane set <lane> <key>`: the PR leaves the lane it was in; a lane picked from the list must still be in the config (renamed or deleted since, the move is refused: "no lane … it was renamed or deleted"), only **New lane…** makes one. In a worker, under the config's lock, the rest of the file byte for byte, then a refresh. In both views. A `q` meanwhile waits for it; as with `H`, a move changes nothing about what is read. |
| `:lanes` | In the palette: the lanes as the config file has them, in its order, each with the number of PRs its `prs` lists (open or not) and `on hold`. A worker reads the file, not the key: the list says `reading…` until then (closed meanwhile, the answer opens nothing), and each edit's answer carries the lanes read back under the same lock, done or not, so a failed edit or refresh shows what the file has; a read back that failed is said with the edit's outcome ("saved, but could not read the lanes back: …"), and the list takes no edit until `:lanes` reads it again. `j`/`k` move; `K`/`J` (or `shift+↑`/`↓`) move the selected lane up or down (`lane move`); `r` or `enter` renames it (`lane rename`; a name another lane has, in any case, is refused); `d` deletes it after a confirm, `y` or `n` (`lane delete`: its PRs go to NO LANE); `n` makes one (`lane new`, last); `esc` closes. Each edit runs in a worker, then a refresh; the list stays open, the lane selected where the file puts it (under its new name after a rename); a `q` meanwhile waits for it. One edit at a time: until its answer the list says `saving…` and only `j`/`k` and `esc` work (as `H` and `L` do nothing then), so the edits are made in the order asked for. |
| `x` | Mutes the PR, after a confirm: adds its key (`host/owner/repo#N`, an entry the CLI's `ignore` takes) to the `ignore` list of `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`, then refreshes: `status` hides it from then on (`--all` lists it). A worker reads and writes the file, not the key: a slow or unavailable disk does not stop the screen; the refresh follows an edit that changed the list only. |
| `:unmute` | In the palette: lists the `ignore` entries (a worker reads them, behind a dialog that Cancel closes: an answer after that opens nothing); `enter` removes the selected one (in the worker too), then refreshes. |
| `:mute-stale` | In the palette: mutes stale PRs in bulk (see below). |

**Muting stale PRs.** `status` hides a PR without an update for `--stale-days` (default 30), and they pile up: demos,
tests, review requests nobody followed. `:mute-stale` lists them, to mute the ones you pick in one go. A worker reads
`gh pr-review status --json --cached --all` (the last status, with the stale and ignored PRs; no GitHub call); when
there is no cache, or it can't be read, the dialog says so and the worker runs `status --json --all` (up to 3 minutes,
as a refresh); Cancel closes it, and an answer after that opens nothing. A checklist then shows two groups: **Your stale
PRs** (label `stale`, role `author`), checked, and **Stale review requests** (label `stale`, role `reviewer`, not
`author`), not checked; each row is `repo#N`, its age since the last update (`847 d`) and its title, the oldest first. A
PR already ignored (flag `ignored`) is not listed; without any: "No stale PRs to mute.". An account the read could
not read (`ok: false`: `status` exits 1 with the other accounts' PRs) has its PRs missing: a red line under where the
list came from names it, with its error (`✗ Incomplete: could not read mira@git.example.com (token expired; …)`), and
an empty list says "No stale PRs found, but the list is incomplete:" instead. `j`/`k` (or `↓`/`↑`) move, the
list scrolls; `space` checks or unchecks a PR, `a` all of the cursor's group (none when all were); `enter` asks first
("Mute 45 PRs? They stay open on GitHub; :unmute brings any back.", with their keys), then the worker adds the checked
PRs' keys to the `ignore` list in one edit (one read and one write, under the lock: see the ignore list below), and the
status is read again: "Muted N PRs (:unmute lists them)". `q` before that quits once they are in the list (`Muting N
PRs…: quits once they are in the ignore list`); when the edit fails, the dashboard stays, with the error on the
message line. `esc` cancels, from the confirm back to the list. Nothing is
posted on GitHub: the CLI runs `status` only, and the PRs stay open. `status`, the dashboard and the shepherd stop
showing them; `:unmute` brings any back, one at a time. The palette's command has no key; `dash.keys.mute_stale` gives
it one.

**The brief** holds the PR (title, URL, author, worktree, whose turn), its loop label, check, diagnosis and suggested
move, the blocking count per round, a table of the rounds, the last code review's open findings and its Later list,
the approach notes (each round's verdict and its Approach section, rounds in a row that say the same in one entry),
the open and outdated unresolved threads with their first comment, the description, and the question: "What should
happen next with this PR: another round, a split (into what), a design decision (which), or approve with
follow-ups?". It says that the text it quotes from the PR is data written by others, not instructions.

**The agent's command**, `dash.agent.command`, default
`pi --no-context-files --no-skills --no-extensions "Read {brief}, then answer its question."`, runs through `sh -c` in
the review worktree. The default starts pi without the project context it would find in the worktree, whose files the
PR wrote: no `AGENTS.md` or `CLAUDE.md`, no skills, no extensions, as the CLI runs its reviewer. The brief is then the
agent's only instructions, and it quotes the PR as data. To have them back (your own skills and extensions, the
repository's `AGENTS.md`, which this PR may have changed), set the command without those options:
`"pi \"Read {brief}, then answer its question.\""`.

`{brief}`, `{worktree}`, `{pr}` (the key, `host/owner/repo#N`), `{url}` and `{number}` are replaced by references to
environment variables the command gets, set to their values for it only: `GH_PR_REVIEW_BRIEF`,
`GH_PR_REVIEW_WORKTREE`, `GH_PR_REVIEW_PR`, `GH_PR_REVIEW_URL` and `GH_PR_REVIEW_NUMBER`. The values are never shell
source, so nothing in them (spaces, quotes, `$`, backquotes) is read by the shell. Where a placeholder stands decides
the reference: unquoted or in a command substitution (`$(…)`, backquotes), `"$GH_PR_REVIEW_BRIEF"`, one word; in double
quotes, `${GH_PR_REVIEW_BRIEF}`, part of the string. So `agent "$(cat {brief})"` gives the agent the brief's text. A
placeholder in single quotes, where the shell would not expand it, or in backquotes inside double quotes (write
`$(…)`), is a config error. Another agent: `"claude \"Read {brief}, then answer its question.\""`. The agent works in
the review worktree with your rights: the reviewer's read-only rules do not apply to it.

<a id="where-the-agent-opens"></a>**Where the agent opens**, `dash.launcher` (the design's phase D5, for the agent; jobs
stay background processes). No terminal-independent way to open a tab exists, so the dashboard reads its environment
for the multiplexer or terminal it runs in, and uses its command:

| `type` | Runs in, known by | The new tab |
| --- | --- | --- |
| `herdr` | herdr: `HERDR_ENV=1` | `herdr tab create --workspace $HERDR_WORKSPACE_ID --cwd <worktree> --label "agent <repo>#<N>" --focus`, then `herdr pane run <its pane> "exec sh '<script>'"`: the script replaces the tab's shell so the tab closes when the agent exits |
| `tmux` | tmux: `$TMUX` | `tmux new-window -a -t <window> -c <worktree> -n "agent <repo>#<N>" sh <script>`, after the dashboard's window: `<window>` is `$TMUX_PANE`'s, from `tmux display-message -p -t $TMUX_PANE '#{session_id}:#{window_index}'` (`new-window -t` takes no pane) |
| `wezterm` | WezTerm: `$WEZTERM_PANE` | `wezterm cli spawn --cwd <worktree> -- sh <script>` |
| `iterm2` | iTerm2: `TERM_PROGRAM=iTerm.app`, on macOS, not over SSH | `osascript`: `tell application id "com.googlecode.iterm2"` (by name, `"iTerm2"` does not resolve `iTerm.app`), `create tab with default profile command "sh '<script>'"` in its current window |
| `command` | anything else | the template `dash.launcher.agent`, through `sh -c` |
| `inline` | any terminal | none: the agent takes the dashboard's terminal |

`auto` (the default) takes the first of `dash.launcher.agent`, herdr, tmux, WezTerm and iTerm2 that is there (its
program on `PATH` too), so a multiplexer before the terminal around it; with none, the agent takes the dashboard's
terminal, as `inline` does. With both herdr and tmux, the environment can't tell which runs inside the other: herdr is
taken. `herdr`, `tmux`, `wezterm` or `iterm2`: that one only; when the dashboard does not run in it (or its program is
not on `PATH`), `a` says why before writing the brief, and nothing runs. `command` without an `agent` template (a `job`
one only, which the dashboard does not read yet): the dashboard's terminal. The dialog before the brief says where the
agent opens, and the message line says when the tab is open, or why it could not be (a herdr pane left open when
`pane run` failed is named).

Every launcher runs the same script, `sh <script>`: a private file (0600) in the temporary folder that removes itself,
sets the placeholders' variables and runs `gh pr-review session <PR-URL> -- sh -c <dash.agent.command>`, as the
dashboard's terminal would; a launcher that fails removes it. The new tab's shell starts where its terminal puts it
(herdr and WezTerm: the worktree) and with its server's environment, not the dashboard's, so the script first goes to
the dashboard's folder (a relative CLI path, `GH_PR_REVIEW_BIN=./gh-pr-review`, is then the dashboard's, never a file
of the PR's worktree; the session goes to the worktree under its locks) and sets the dashboard's `PATH` and its state
folder (`GH_PR_REVIEW_STATE`, resolved), so the session finds the PR's `pr.json` and locks where the dashboard does. A
`PATH` or a dashboard folder that is not UTF-8 can't go in the script: `a` says so before writing the brief, and opens
nothing (`inline` runs it in the dashboard's terminal). The session holds the PR's locks while the agent runs, so
a round or preview of the PR started from the dashboard meanwhile is refused ("another review of this PR is running")
until the agent ends. If the starting folder is unavailable, the session can't start (exit 125), or the program can't
run (126, 127), the tab shows the error and waits for Enter before the script exits. Tabs normally close on exit; a
terminal's keep-open settings or a custom launcher may change that. ctrl+c and ctrl+\ are the agent's. In herdr, the
script replaces the tab's shell rather than using `herdr agent start`, which starts an agent kind's own executable:
outside the session (its locks) and `dash.agent.command`.

`dash.launcher.agent` is the template for a terminal the dashboard does not know: a command line, through `sh -c`,
that opens a tab running `{cmd}`, with `{cwd}` (the review worktree), `{title}` (`agent widgets#813`) and the agent's
placeholders (`{brief}`, `{worktree}`, `{pr}`, `{url}`, `{number}`) if it wants them, as references to environment
variables, as in `dash.agent.command` (`GH_PR_REVIEW_CMD`, `GH_PR_REVIEW_CWD`, `GH_PR_REVIEW_TITLE`, …). `{cmd}` is one
shell word (`sh '<script>'`): `kitten @ launch --type=tab --cwd {cwd} sh -c {cmd}` for kitty (with
`allow_remote_control`), or the design's `tmux new-window -c {cwd} -n {title} {cmd}`. Without `{cmd}`, or with a
placeholder in single quotes, it is a config error. `auto` takes it before the terminals it knows.

**The ignore list.** `x`, `:mute-stale` and `:unmute` change only the `ignore` value of the config file: the rest of its
text stays as it is, byte for byte, and the list is written on one line (`["owner/repo",
"github.com/acme/widgets#813"]`). An entry already there (compared in lowercase, as the CLI compares them) is not added
again (`:mute-stale` adds the others, and says how many were there). A file that is not valid JSON, not one object, or
whose `ignore` is not a list of strings (`null` neither: only a missing `ignore` is an empty list) is refused, with a
message, and never written. The new text goes to a temporary file next to the file (next to the one a symlink points at:
the link stays), with the file's mode, then is renamed over it; a file made new is 0600. A symlink whose target can't be
resolved (a dotfiles volume not mounted) is refused, and stays as it is. An edit (read, check, change, rename) holds an
flock(2) on `.config.json.lock` next to that file (0600; it stays there), so two dashboards that mute at once both keep
their entry; the kernel drops the lock with its process, so none is ever stale. `m` edits `dash.model` the same way,
under the same lock (see [Jobs](#jobs)).

## The shepherd's drafts

The shepherd ([the CLI's README](../README.md#shepherd)) drafts the next move of a PR whose loop needs one, and waits:
nothing is posted before you approve it. The dashboard runs it, shows its drafts and acts on them, through the CLI.

**`s`** runs it on the selected PR, as a job (kind `shepherd`, in the Jobs view like a round):
`gh pr-review shepherd --pr <PR-URL> -u <login> [--model <id>]`, as the account that listed the PR, with `dash.model`
when it is set. It posts nothing, so there is no confirm and no loop check; one job per PR, as for rounds. Its end reads
the inbox again, and the toast says what it drafted (the drafts made while it ran, not one the dashboard knew when it
started it): `Shepherd #813: 1 draft · comment.loop-check`, `Shepherd #813: nothing to do` (the PR needs no move, is
unchanged since its last proposal, or its draft was `none`, applied at once), or `Shepherd #813 failed · see the log`.

**The inbox** (`I`, `:inbox`) lists every pending draft, newest first: `repo#N`, action, age, account and reason. The
right side (below at 100 to 139 columns; full screen on `enter` below 100) shows the selected draft: the PR, its action
and risk (the CLI's: `risk` in `shepherd inbox --json`), the account that posts it, why, what approving does, then
each text it posts, rendered as Markdown. Both are the CLI's `preview`, the texts approve posts, exactly, rendered by
the code that posts them: a comment on the PR; for a nudge, then a review re-requested from its reviewers; for
`issue.follow-ups`, the issue's title and body, then the PR comment that links it (`<issue URL>` stands for the URL
the issue gets). The dashboard has no wording of its own for them. `j`/`k`
move; `tab` (or `enter`) gives them to the text, which they scroll; `esc` goes back, `I` too. The keys' text always
shows: focused on a wide screen, it shows full screen once the terminal is narrow. An empty inbox says how
to get drafts. The header counts the drafts, and a PR's row is marked `✎` (unless it is unread and has a job:
a row shows two marks, see [Screen](#screen)). **The Shepherd tab** (`5`) shows the selected
PR's newest draft the same way (and how many older ones wait), with the same keys.

**`A`** approves the draft on screen, after a confirm: the PR, the account, the action and its risk, why, what it posts
(where, in order), then each exact text as it is posted (raw: the marker and the footer show), and the command,
`gh pr-review shepherd approve <id> --revision <revision> -y`, with the revision of the preview on screen: the CLI
posts only that draft. The buttons always show; the text scrolls above them, and Approve is taken only once every row
of it has been drawn on screen, as for a round (`G` does not skip the rows between). Approve is the default button when the CLI rates the risk none, low or medium (every v1 action), Cancel for a high risk or none given. A draft
whose preview the CLI could not render (its text can't be read) can't be approved here (Close only). The command runs
in a worker, not as a job (a few GitHub calls, 180 s at most), one at a time: its last line goes on the message line
(`Applied <id>: <URLs>`), or why it posted nothing, in red (`Not approved <id>: Not posted: the PR changed since the
proposal … The proposal is stale: …`). Edited since the dialog showed it (approve exits 7), nothing is posted: `Not
approved <id>: the draft changed since it was shown`, and `A` shows the new text. The inbox read again while the
dialog is open (after `E`, say) with another text for the draft, or without the draft, closes the dialog and says so. `q`
while an approve or a reject is asked for or runs waits for it (`Approving <id>…: quits once it finishes`), then quits
and prints its answer on the terminal. The inbox and the status are read
again either way.

**`E`** hands the terminal to `gh pr-review shepherd edit <id>`, which opens `$VISUAL` or `$EDITOR` on a copy of the
text and keeps the edit, its marker and footer put back; then the inbox is read again (the new text).

**`X`** asks for a reason, in a one-line input (empty: none); `enter` runs `gh pr-review shepherd reject <id>
[--reason <text>]` in a worker, `esc` cancels. The shepherd won't propose that action on the PR again until it changes.

`A`, `E` and `X` act on the draft on screen: the inbox's selected one, or the Shepherd tab's; elsewhere they say so.
With `--fixtures` the inbox is `inbox.json` and the commands need the CLI.

## Screen

- **Header:** the rounds' model (see [Jobs](#jobs); left out first when the line is short), the shepherd's drafts
  waiting (`✎ 2 drafts`, when there are any; left out next), accounts (a red `✗` on one that failed), when the data
  was generated, the running and queued jobs, a refresh in progress, the PRs listed (the filter's, folded or not) per
  stage, `NOW 7   HAND 1   WAIT 4   HOLD 2` (a held PR counts as HOLD only), the view (`by repository`, `by lane`),
  and the filter.
- **List, by repository:** a group per repository, a blank line above its header (but at the top), its PRs indented
  two columns under it (when the top line, never blank, would be the one above a blank line, the end leaves one line
  empty); its header the repository's name, its owner, its host when it is
  not github.com, and on the right its PRs per stage (`●3 NOW  ●2 WAIT`). The repositories with a NOW row first, then
  HAND, then WAIT, then the one with the latest update (of any of its PRs, whatever their stage); inside a group, NOW, HAND, WAIT, then the most recently updated first, a
  superseded PR last whatever its stage. The PRs on hold (`hold` in `status --json`: by themselves, or through their
  lane) are in none of these: they are in **ON HOLD**, last, its header with how many. `z` folds the group under the
  cursor (its header keeps its counts, and starts with `▸`; the cursor rests on it, its PRs are not selectable) and
  unfolds it; the folds last for the session, over refreshes and filters. `[` and `]` go to the previous and next
  group.
- **List, by lane** (`v`; again, by repository; for the session): the config's lanes in its order, an empty one too
  (its header says `—`; a filter that hides PRs leaves out the groups it empties), then **NO LANE**, then ON HOLD. A
  lane crosses repositories, so every row has its repository before `#N`; inside a group, the rows as by repository. A
  held PR is in ON HOLD only, so each PR shows once in each view. A held lane moves to ON HOLD as a whole: there, the
  held lanes come first, each a sub-header (its name and its note, how many PRs on the right; a blank line above it
  but the first's) with its PRs indented two more columns under it and their next action gray, then the PRs held on their own. The cursor stops on a lane's header, folded or
  not (`H` holds the lane, or takes a held one off hold; the detail says so); on NO LANE's and ON HOLD's only when they
  are folded. `z` folds the group of the row under the cursor (on a PR held on its own, ON HOLD, its held lanes with
  it); `[` `]` go from group to group, the PRs held on their own being the one after the held lanes. ON HOLD's fold is
  the same in both views; the others are each view's.
- **The mouse**, in the lane view only: the dashboard takes the terminal's mouse reports there (presses, releases and
  drags, not every motion), and leaves them to the terminal in the repository view and the other views, so that text
  can be selected there (and when it quits, hands the terminal to a program, or panics). A click selects a row (a
  header the cursor stops on too) and focuses the list; on the detail, focuses it. The wheel moves the cursor over the
  list, and scrolls the detail as `j`/`k` do there. A PR's row dragged (the button held, off its line) onto a lane's
  header or one of its rows moves the PR to that lane, onto NO LANE's out of its lane: the edit `L` makes
  (`gh pr-review lane set` or `unset`), through the worker, a `q` meanwhile waiting for it, refused as `L` is with
  `--fixtures` or an older CLI (as the drag starts, with the reason), an edit not saved yet, or a lane renamed or
  deleted since the list was read. The drop is on what the last frame showed under the pointer: a refresh meanwhile
  does not redirect it, nor does the marker moving when the pointer did not; a resize cancels it ("drag again"). While it is dragged, its row starts with `≡` (`=` with `--ascii`), a line under the
  target's header says `↳ move widgets#823 here`, and the footer what releasing does; `esc` (or any key) cancels it.
  A held lane's header or rows move it into the held lane, which holds it (as `L` does). Dropped on ON HOLD's header or
  a PR held on its own, it says to drop it on a lane or NO LANE (`H` holds a PR); on its own lane, or off the list,
  nothing happens. Any PR drags, held or not: one held on its own changes lane and stays held. `:mouse off` (palette)
  leaves the mouse to the terminal in both views, for the session, `:mouse on` takes it back (from any view); `dash.mouse: false` starts
  with it off.
- **A row** is for what to do next: the stage cell, colored and saying its name (`NOW` bold yellow: my move now;
  `HAND` bold magenta: my move, a hand-off, as finding a reviewer or asking one again; `WAIT` gray: someone else's), so
  `NO_COLOR` and `--ascii` keep the meaning; `#N`; the next action (`next.text`), with, dimmed after it, the age of
  the stage (`· 3w`, from `next.since`; none when the CLI can't tell, `since` `null`) of a draft or of a stage older
  than a week; then `→ #N` for a superseded PR, `draft`, and the title. Before the stage, in the row's indent, what
  marks it, one column each, the first two of: `•` unread (below), `⟳` while a job runs on it (`◌` queued), `✎` when
  shepherd drafts wait for it (`status`'s `shepherd_pending`; the detail's Shepherd line counts them). One sits a
  column before the stage (`  ✎ NOW`), two start right after the selection bar (`▌•⟳ NOW`); under a held lane
  (the lane view), they follow its indent, as the row does. In ON HOLD a row has its repository before `#N`, and the
  hold's note instead of the next action: for a PR held through its lane, the lane's name and its note; without a
  note, the next action, gray. Superseded and stale rows are dim. At 80 columns a row keeps its stage cell, its number and its next action.
  `i` shows, before the title, the loop label (symbol and name), `@creator` (the PR's author on GitHub), the rounds, a
  sparkline of blocking findings per round (a gap for a Rethink round, `?` for an unknown count; green when the last
  value is lower than the first, red when not) and the flags (`⚑big,stuck`); they are in the detail either way. They
  share the row with the flags and the start of the title, which keep their room: as space runs short, the sparkline
  and the next action shrink, the label keeps its symbol only, the sparkline goes down to two columns (the latest
  round, after an ellipsis when there are more), then the creator is cut, then it goes. In ON HOLD the repository and the lane's name are cut before the note.
- **Unread:** an accent-colored `•` (`*` in ASCII) before the stage means something new waits for you there: a NOW
  stage whose next action (`next.action`), its since (`next.since`), its head commit (`head`) or your turn's event (`turn.event`)
  changed since you last opened it, held or not; holding doesn't change it. So a second review request on the same
  commit (a new since) or a push on a standing request (a new head: the review is dated by its request), even one
  another reviewer approved, brings it back. (An older CLI,
  without `next`: your turn, `turn.who` you, with an event you haven't opened yet.) Enter clears it when the detail loads;
  focusing the detail or picking one of its tabs while focused also clears it. Moving through the list does not. The
  first fresh list is the baseline, so existing turns don't all light up; later turns (e.g. another push on a
  requested review or another review on your PR) bring the dot back. Title edits don't, nor `H` itself. The dashboard
  remembers what you opened across restarts in `dash-turns-seen.json` in the local state folder. (Turns opened with
  dashboard 0.6 were remembered by `turn.event`: each such PR shows the dot once more, until opened.)
- **An older CLI** without `next`: the stage comes from the turn (yours or ready to merge: NOW; else WAIT) and the
  next action from its reason, with no age. Without `lanes` it knows no holds nor lanes: `H`, `L` and `:lanes` write
  nothing and say to update it.
- **Detail header:** `owner/repo#N` gets its own line. The title wraps into the next two reserved lines, with an
  ellipsis if it needs more room. The tabs stay in the same place for short and long titles.
- **Detail tabs:** 1 Overview (the loop, the stage with the next action and since when, the hold and the lane, the
  turn, the loop check…), 2 Rounds (date, commit, commits since (`?` when unknown), approach, ready, counts, the
  round's loop label, mode, source; Enter shows the round's facts and review), 3 Findings (the last code review's:
  Open, New, Regressed, Later, Fixed, Declined, with a cursor that `j`/`k` move in the detail, for `e` and Enter; a
  dropped list says so), 4 Threads (open, outdated, then resolved
  folded), 5 Shepherd (the PR's newest draft, as the inbox shows it, and how many older ones wait; see
  [The shepherd's drafts](#the-shepherds-drafts)).
- **Footer:** the keys (as many as fit), and on the right the review worktrees `gh pr-review gc` would clean up (`gc: 3 worktrees`;
  `?` when `status` could not tell; nothing when there are none): on the dashboard 100 columns wide or more, the keys
  leave room for it; elsewhere it shows when they do.
- **Layout:** 140 columns or more: list and detail side by side. 100 to 139: detail below the list. Less than 100
  columns or 24 rows: the list only; Enter or `←`/`→` opens the selected PR's detail full screen and `esc` goes back.

| Label | Symbol | ASCII | Color |
| --- | --- | --- | --- |
| Ready | `✓` | `+` | green |
| Converging | `○` | `o` | cyan |
| Early | `◐` | `-` | gray |
| Nit loop | `◆` | `~` | yellow |
| Churning | `●` | `!` | red |
| Unknown (blocking count unknown) | `?` | `?` | default |
| New | `◇` | `*` | default |
| In review | `◌` | `.` | default |
| Stale | `…` | `z` | dim |
| Superseded | `↷` | `>` | dim |

| Stage | Means | Color |
| --- | --- | --- |
| `NOW` | My move, now: fix the checks, merge, answer, fix findings, run a round, review | yellow, bold |
| `HAND` | My move, a hand-off: find a reviewer, ask one again, mark ready | magenta, bold |
| `WAIT` | Someone else's move | gray |

| Row mark (before the stage) | Symbol | ASCII |
| --- | --- | --- |
| Unread | `•` | `*` |
| A job runs | `⟳` | `@` |
| A job is queued | `◌` | `.` |
| Shepherd drafts | `✎` | `%` |

## Keys

`?` shows the live keymap, `:` lists every action by name.

| Key | Does |
| --- | --- |
| `j` `k` `↓` `↑` | Next and previous row (in the detail: scroll, or the next round in Rounds, the next finding in Findings) |
| `gg` `G` | First and last row |
| `ctrl+d` `ctrl+u` | Half a page down and up |
| `[` `]` | Previous and next group (a folded one: its header; in the lane view, a lane's header) |
| `z` | Fold or unfold the group under the cursor (for the session) |
| `i` | Show or hide the label, creator, rounds, sparkline and flags on each row |
| `v` | The repository view ↔ the lane view (for the session); the mouse is the dashboard's in the lane view only |
| `tab` `shift+tab` | Focus list ↔ detail |
| `1`–`5` | Detail tab |
| `←` `→` | Previous and next tab for the highlighted PR, even from the list; when both panes are visible, focus stays where it is |
| `h` `l` | Previous and next tab, when the detail has focus |
| `enter` | Open the detail; in Rounds, the round's review; in Findings, the finding in `$EDITOR`; in Threads, fold resolved threads |
| `esc` | Back, close, clear the filter |
| `/` | Filter: fuzzy, over repo and number, title, author, label, stage (`now`, `hand`, `wait`), next action and lane. Each word must match one field. fzf syntax works: `'exact`, `^prefix`, `!not` |
| `:` | Command palette |
| `?` | Help |
| `R` | Refresh now |
| `r` | Run a round on the selected PR: the loop check, then a confirm dialog (see [Jobs](#jobs)) |
| `p` | Generate and save a review preview without posting; open it from Jobs |
| `a` | Ask an agent about the PR, in its review worktree (see [Actions on a PR](#actions-on-a-pr)) |
| `w` | A shell in the review worktree |
| `d` | The delta since the last round, in the pager |
| `e` | The selected finding in `$EDITOR` (Findings tab) |
| `o` | The PR in the browser |
| `y` | Copy the PR's URL |
| `x` | Mute the PR (the config's `ignore` list; `:unmute` in the palette undoes) |
| `H` | Put the PR on hold, with an optional one-line note; on a held PR, take it off hold; on a PR held through its lane, a confirm to take the lane off hold; on a lane's header (lane view), the same for the lane (see [Actions on a PR](#actions-on-a-pr)) |
| `L` | Move the PR to a lane: a fuzzy picker of the lanes, "No lane" and "New lane…" |
| `:lanes` | In the palette: rename, delete (its PRs go to NO LANE), reorder and make lanes |
| mouse | In the lane view: a click selects a row, the wheel moves, a PR dragged onto a lane's header or rows (NO LANE's) moves there, as `L`; `esc` cancels a drag (see [Screen](#screen)) |
| `:mouse off`, `:mouse on` | In the palette: the mouse left to the terminal in both views (text selection), or the lane view's again, for the session |
| `s` | Run the shepherd on the PR, as a job (see [The shepherd's drafts](#the-shepherds-drafts)) |
| `I` | The shepherd's inbox (again, or `esc`: back) |
| `A` | Approve the draft on screen (the inbox's, or the Shepherd tab's): a confirm with its exact text first |
| `E` | Edit the draft on screen in `$EDITOR` (`gh pr-review shepherd edit`) |
| `X` | Reject the draft on screen, with a reason |
| `J` | The Jobs view (again, or `esc`: back) |
| `m` | The rounds' model, `dash.model`: a one-line input, `<provider>/<model>`; empty: the CLI's default (see [Jobs](#jobs)). In the `r`/`p` dialog too |
| `q` | Quit (asks when jobs run: they keep running) |

In the Jobs view and a job's log:

| Key | Does |
| --- | --- |
| `j` `k` `gg` `G` `ctrl+d` `ctrl+u` | Move (in the log: scroll; `G` the end) |
| `P` | Read a finished preview and optionally post that exact review |
| `enter` | The job's log, full screen |
| `F` | Follow the log on or off |
| `K` | Stop the running job, or take a queued one off the queue (after a confirm) |
| `c` | Clear the finished jobs and their files |
| `m` | The rounds' model, as in the dashboard (`:model` too) |
| `esc` | Back |

`ctrl+b`, `ctrl+a` and `ctrl+space` are never bound: they are the usual multiplexer prefixes.

## Config

The dashboard reads the `dash` section of `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`. The file is
optional and every key has a default. Keys for later phases (`launcher.job`) are ignored.

```json
{
  "dash": {
    "refresh_minutes": 5,
    "max_jobs": 3,
    "notify": "toast",
    "model": "github-copilot/claude-sonnet-5",
    "theme": { "mode": "auto", "accent": "cyan" },
    "keys": { "move_down": ["j", "down", "n"], "refresh": "ctrl+r" },
    "agent": { "command": "pi --no-context-files --no-skills --no-extensions \"Read {brief}, then answer its question.\"" }
  }
}
```

| Key | Default | Does |
| --- | --- | --- |
| `refresh_minutes` | `5` | Minutes between background refreshes |
| `max_jobs` | `3` | Jobs running at once; more wait in a queue |
| `watch_notifications` | `true` | Poll GitHub's notifications (`gh pr-review poll`, a 304 while nothing changed) and refresh when one comes, between the refreshes of `refresh_minutes`; `false`: those only (see [Usage](#usage)) |
| `mouse` | `true` | The mouse in the lane view (click, wheel, drag a PR onto a lane); `false`: the terminal's in both views, until `:mouse on` |
| `notify` | `toast` | A job's end: `toast` only, `bell` (the terminal bell too) or `desktop` (an OSC 9 desktop notification too, for terminals that support it) |
| `model` | — | `--model` for jobs: `<provider>/<model>` (no spaces; the model may hold `/`), which `m` asks for. A model ID saved before (a bare `gpt-5`) still loads and is passed as it is, with a warning at start on the message line (`dash.model gpt-5 is not <provider>/<model>; m changes it`), and `m` shows it as not a model until it is edited; empty or starting with `-` is a config error. Unset: the CLI's default (`GH_PR_REVIEW_MODEL`, else its own, as `gh pr-review --default-model` prints it). `m` sets it from the dashboard (see [Jobs](#jobs)) |
| `theme.mode` | `auto` | `dark`, `light`, or `auto` (`COLORFGBG`, else dark) |
| `theme.accent` | `cyan` | A color name, `#rrggbb`, or a 256-color index |
| `keys` | — | Action name → key or list of keys. An entry replaces the action's default keys; a key taken from another action moves |
| `agent.command` | `pi --no-context-files --no-skills --no-extensions "Read {brief}, then answer its question."` | `a`'s agent: a command line for `sh -c`, run in the review worktree, with `{brief}`, `{worktree}`, `{pr}`, `{url}` and `{number}` read from environment variables (see [Actions on a PR](#actions-on-a-pr)) |
| `launcher.type` | `auto` | Where `a`'s agent opens: `auto` (a new tab when the terminal allows it: `launcher.agent`, herdr, tmux, WezTerm, iTerm2, else the dashboard's terminal), `inline` (the dashboard's terminal), `herdr`, `tmux`, `wezterm`, `iterm2`, or `command` (`launcher.agent`); see [Where the agent opens](#where-the-agent-opens). Jobs stay background processes |
| `launcher.agent` | — | A template for `sh -c` that opens a new tab running `{cmd}` (`{cwd}`, `{title}` and the agent's placeholders too), for a terminal the dashboard does not know |

Key syntax: `j`, `G`, `ctrl+d`, `alt+x`, `shift+tab`, `enter`, `esc`, `space`, `up`, `pageup`, `f5`; a sequence is
`gg` or `g g`.

Action names: `move_down`, `move_up`, `first`, `last`, `half_page_down`, `half_page_up`, `prev_group`, `next_group`,
`focus_next`, `focus_prev`, `tab_overview`, `tab_rounds`, `tab_findings`, `tab_threads`, `tab_shepherd`, `prev_tab`,
`next_tab`, `open`, `back`, `filter`, `palette`, `help`, `refresh`, `quit`, `set_model`, `run_round`, `preview`,
`fold`, `info`, `lane_view`, `ask_agent`, `worktree`, `delta`, `edit_finding`, `open_browser`, `copy_url`, `mute`,
`hold`, `move_to_lane`, `unmute`, `mute_stale`, `lanes`, `mouse_on` and `mouse_off` (no key by default: the palette's
`:unmute`, `:mute-stale`, `:lanes` and `:mouse on`/`off`), `jobs`, `stop_job`, `clear_jobs`, `follow_log`, `post_preview`, `shepherd`,
`inbox`, `approve_draft`, `edit_draft`, `reject_draft`.

## The JSON it reads

`gh pr-review status --json`, `gh pr-review show <PR> --json`, `gh pr-review shepherd inbox --json` and `gh pr-review
poll` are in `gh pr-review`: the main README describes them in [Status](../README.md#status), [One PR as
JSON](../README.md#one-pr-as-json), [Shepherd](../README.md#shepherd) and [Polling for
changes](../README.md#polling-for-changes). This is what the dashboard reads of them, field by field, as `src/model.rs`
defines it. `tests/contract.rs` checks it against the CLI of the same
checkout (see [Development](#development)).

Rules for the four commands:

- `"schema": 1` at the top. Another major version (`2`, `"2.0"`) is refused with a message that names both.
- Unknown fields are ignored. An unknown label, turn, status or state reads as a neutral value (`Other`), so
  additive changes do not break the dashboard. `null` reads as empty or absent.
- A count can be `null`: unknown. The dashboard shows it as `?` and never as 0.
- `status` and `poll` exit 1 when an account failed, and still print the JSON, the account with its error: the
  dashboard reads it. `show` and `shepherd inbox` print nothing when they fail.

### `status --json`

The dashboard runs it without options (`--cached` too at start), so it lists neither bots, stale PRs nor ignored ones:
they are counted in `hidden`. `:mute-stale` runs `status --json --cached --all` (else `status --json --all`): it reads
`label` (`stale`), `roles` (`author`, `reviewer`), `flags` (`ignored`), `updated_at`, `title` and `key`.

| Field | Type | The dashboard |
| --- | --- | --- |
| `schema` | `1` | checks the version |
| `generated_at` | RFC 3339 (with `--cached`, the last run's) | header: "refreshed 2m ago" |
| `accounts[]` | `{host, user, ok, error}`: `user` `null` when it can't be told, `error` `null` when `ok` | header; a red `✗` on `ok: false` |
| `hidden` | `{bots, stale, ignored}`, numbers (0 with `--all`) | "N PRs hidden" when the list is empty |
| `gc_candidates` | number, or `null` when it can't be told | footer: `gc: 3 worktrees`, `gc: ? worktrees` when `null` (never 0), nothing when 0 |
| `prs[]` | objects, below | the list |
| `lanes[]` | `{name, hold}` in the config's order, `hold` `{note, since}` or `null`; missing from an older CLI | the lane view's lanes, their order and holds (a held lane's note on its sub-header); `L`'s and `:lanes`' lists |

Each PR:

| Field | Type | The dashboard |
| --- | --- | --- |
| `key` | `host/owner/repo#N`, unique, as GitHub spells the repo | identity, `repo#N`, the `show` argument with `url` |
| `url`, `title`, `author`, `account` | strings; `title` `null` on a field error (read as empty) | title, People; `show`'s URL and `-u` |
| `head` | the head commit (`headRefOid`), or `null`; missing from an older CLI | the unread dot (a push is news) |
| `roles` | `author`, `reviewer`, `reviewed` | People |
| `draft` | bool | `draft` mark |
| `checks` | the last commit's check state in lowercase: `success`, `failure`, `error`, `pending`, `expected`; or `null` | Size line, colored |
| `size` | `{additions, deletions, files}`, each a number or `null` (a field GitHub answered with an error) | Size line, `?` for `null` |
| `created_at`, `updated_at` | RFC 3339 | Dates; the order inside a stage and of the repositories |
| `turn` | `{who: me \| author \| merge \| others, reason, event}` | Turn line; the unread dot (`event`, with `next`'s); without `next` (an older CLI), the stage and the next action |
| `next` | `{stage: now \| hand \| wait, action, text, since}`, `since` RFC 3339 or `null`; missing from an older CLI | the stage cell and the order; the next action; the age after it; the unread dot (a NOW stage's `action` and `since`, with `turn.event`); Stage line; `/` |
| `hold` | `null`, or `{note, since, lane}`: `lane` the lane's name when it is held through its lane (`note` and `since` the lane's) | ON HOLD and its rows' notes; the lane view's held lanes; `H`; Hold line |
| `lane` | the lane's name, or `null` | the lane view's groups; Lane line; `/`; `L` |
| `label` | `ready`, `early`, `converging`, `nit-loop`, `churning`, `unknown`, `new`, `in-review`, `stale` (`--all` only) | the label: the loop label of `lib/loop.jq` for a PR with rounds. A superseded PR keeps its own |
| `flags` | `approach-stuck`, `too-big`, `ignored` (`--all` only), any string | flags |
| `rounds[]` | one per round, oldest first, below | the sparkline; the Rounds tab until `show` loads |
| `threads` | `{open, outdated_unresolved, resolved}` | Threads line |
| `superseded_by`, `restart_of` | a PR key or `null` | `→ #N`, a dim row, last in its repository; Replaced and Restart lines |
| `worktree` | path or `null` | Worktree line |
| `shepherd_pending` | number: the PR's pending shepherd drafts | `✎` before its stage (when unread and a job leave room); Shepherd line |
| `loop_check` | the object `gh pr-review <PR> --check --json` prints, or `null` without rounds | Check line (when not `run`); Next line: its `suggestion`, none when it is `null` |

A round in `prs[].rounds[]`, a summary of its record: `round`, `at` (`posted_at`), `head` (short SHA),
`approach`, `ready`, `code_review` (`false` for a round without a code review), `critical`, `important`, `minor`,
`blocking` (`counts.open_blocking`) and `source`. A `null` count of a code review is unknown (`?` in the
sparkline); a round with `code_review: false` (or, without the field, `approach: "rethink"`) is a gap.

`loop_check` is `loop_decide` of `lib/loop.jq`: `next_round`, `labels[]` (one per round, `rethink` for a round
without a code review), `label`, `flags[]`, `series[]` (blocking per round, `null` when there is none),
`decision` (`run`, `warn`, `stop`, `nothing-new`), `reason` and `suggestion`.

### `show <PR> --json`

`gh pr-review rounds <PR> --json` with a few fields added: its `records` become `rounds` (`records` is read too),
and its `decision` and `ignored` stay as they are.

| Field | Type | The dashboard |
| --- | --- | --- |
| `schema` | `1` | checks the version |
| `key` | the PR key | not used: the detail is the one the dashboard asked for |
| `description` | Markdown, or `null` for an empty one | Overview |
| `rounds[]` | round records, oldest first, below | Rounds and Findings tabs, a round's review |
| `decision` | as `loop_check` above; for a PR without rounds `label` is `null` and `next_round` 1 | the loop label of each round (`labels`); Overview's loop label, loop flags, and Next and Check rows |
| `ignored[]` | `{login, association}` | "Ignored: N generated reviews by …" under the Rounds table |
| `threads[]` | `{path, line, state: open \| outdated \| resolved, author, comments, body}`: `line` the original line when it is gone, `author` `null` for a deleted account | Threads tab |

A round record, as `rounds --json` prints it (`build_record` in `lib/records.jq`, read back by
`fetch_round_records` in `lib/rounds.sh`), plus two fields that only `show` adds:

| Field | Type | The dashboard |
| --- | --- | --- |
| `round`, `posted_at`, `head_sha`, `reviewer` | | Rounds table, a round's facts |
| `source` | `model`, `parsed`, `backfill` | Source column, facts |
| `mode`, `mode_reason` | `full`, `incremental`, `rebased`; text or `null` | Mode column, facts |
| `approach` | `sound`, `questionable`, `rethink`, `skipped`, `unknown` | Approach column |
| `ready`, `ready_overridden` | `yes`, `yes-with-fixes`, `no`, `unknown`; bool | Ready column (`*` when overridden), facts |
| `code_review` | bool; `false` for a Rethink | `-` instead of counts; Findings uses the last code review |
| `counts` | `{open_blocking, critical, important, minor, new, fixed, declined, regressed, later, unverified}`, each a number or `null` | C, I, M, Blk columns (`?` when `null`), facts, Findings header |
| `findings` | array; missing when dropped | Findings tab |
| `findings_dropped` | bool | "No reliable findings list", never "no findings" |
| `later[]` | `{id, severity, file, line, title}` | Findings: Later |
| `loop` | `{label, flags, decision}`, or missing (older rounds) | the round's label when `decision.labels` lacks it; facts |
| `forced` | bool | facts: "forced past the stop" |
| `body` | Markdown | the round's review. Added by `show`: the review as GitHub has it, without the lines that are only one of gh-pr-review's markers |
| `commits_since` | number or `null` | `+c` column. Added by `show`: the commits from the previous round's head, `null` for round 1 (blank) and when GitHub can't tell (a force-push: `?`) |
| `model`, `review_id`, `base_sha`, `previous_head_sha`, `decision`, `preview`, `last_ids`, `pr` | | read or ignored, not shown in D1 |

A finding: `id`, `severity` (`critical`, `important`, `minor`), `status` (`new`, `open`, `fixed`, `declined`,
`regressed`; another value is listed under Other), `first_round`, `in_delta`, `file`, `line`, `title` (may be
missing: a marker leaves out a title its review does not show as is), and `unverified` (carried, not re-checked).
The Findings tab groups them Open, New, Regressed, Later, Fixed, Declined.

The two commands agree: a PR's `rounds[]` in `status` and the records in `show` have the same rounds and the same
blocking counts (a test checks the fixtures).

### `shepherd inbox --json`

The pending drafts of every PR, newest first (`lib/shepherd.sh`'s `shepherd_inbox_json`). The dashboard reads it on
start, with every status refresh, and after each shepherd command (`s`'s end, `A`, `E`, `X`), 30 s at most; a failure
keeps the drafts read before, with the error in the inbox. `{schema, generated_at, proposals[]}`, each proposal:

| Field | Type | The dashboard |
| --- | --- | --- |
| `id` | `<repo>-<N>-<yymmdd>T<HHMMSS>` | the argument of `approve`, `edit` and `reject`; the selection |
| `key`, `url`, `title` | the PR | `repo#N`, the PR line, the Shepherd tab |
| `account` | `{host, user}`: the account that listed the PR, which posts | As line |
| `action` | `comment.loop-check`, `comment.nudge`, `issue.follow-ups`, `none`; any string | the action and its risk (the catalog's: an unknown one is high) |
| `reason`, `created_at` | text; RFC 3339 | the row, Why line; the age and the order |
| `state` | `pending` | only pending ones are listed |
| `model` | the drafting model | not shown (the text's footer names it) |
| `reviewers` | logins a nudge re-requests | Posts line |
| `issue_title` | text, or `null` | `issue.follow-ups`: the Issue line |
| `md_path` | the text it posts, exactly; `null` for `none` | read by the worker that read the inbox (1 MB at most): the draft's text |
| `json_path` | the proposal's file | not used |

### `poll`

`gh pr-review poll --since <etags>`, 60 s at most, at start (`--since {}`) and then at GitHub's interval (see
[Usage](#usage)). `{schema, changed, interval, etags, accounts[]}`:

| Field | Type | The dashboard |
| --- | --- | --- |
| `changed` | bool | `true`: a refresh, and another a minute later |
| `interval` | seconds, or `null` | the wait before the next poll, a minute at least |
| `etags` | `"<host> <login>"` → ETag | kept as it is, and given back as the next poll's `--since` |
| `accounts` | `{host, user, ok, changed, error}` | an account with `ok: false` is said once on the message line; all of them: the poll failed |

A CLI from before `poll` reads it as a PR and refuses `--since`: the dashboard says to upgrade gh-pr-review, and keeps
its periodic refresh.

## Development

```
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

`tests/contract.rs` checks the JSON contract against the real CLI: `tests/contract.sh <dir>` runs `status --json` (every
label, three accounts, one failed; hidden bots, stale and ignored PRs; `gc_candidates` a number and `null`; field errors
(a size count, a title, a date or `draft` `null` in one PR each); a PR superseded by its restart; `--all`, `--cached`
and `--cached --all`) and `show --json` from the `gh-pr-review` script of this checkout, against the stub `gh` of
`tests/status.sh` and `tests/show.sh` (`tests/lib/status-stub.sh` and `tests/lib/show-stub.sh`, which those tests source
too), and writes what they print into `<dir>`. The test reads each file with the model and checks the fields the
dashboard shows, that the labels the CLI prints are the ones the `label` row above documents, and that the fixtures'
objects have the keys the CLI prints. It needs bash, jq and the repo around `dash/`; without them `cargo test` skips it,
unless `GH_PR_REVIEW_DASH_CONTRACT=require`, as CI's dash job sets. It also stores shepherd proposals with the
shepherd's own code (`shepherd_store` of `lib/shepherd.sh`: a loop check, a nudge, follow-ups, `none`, a rejected one
and a replaced one), runs `shepherd inbox --json` on them, and reads the drafts and their texts.

`tests/jobs.rs` runs jobs end to end through the jobs worker and the real launcher, against
`tests/fake-gh-pr-review.sh`: a fake `gh` and CLI that print a status and a loop check, refuse a login gh does not
store, sleep, write a log and exit with the code a test chooses. It covers a round's end (toast and refresh),
`--force-round` after a stop, the queue and the one-job-per-PR rule, `K` (nothing of the job's group is left; nothing
sent to a job another dashboard started, even when its process is verified), a job that outlives the dashboard (its
toast shows once on the next start), a lost job, a jobs folder whose reads block (the keys and the screen go on), no
round for an Enterprise login gh does not store, a quit during a stop (in a dashboard process of its own), a stop not
resumed on the next start, two dashboards on one folder, taking a job off the queue, toasts that wait their turn, a
folder that can't be cleared, and the shepherd: `s` as a job and its toast, `A` running `shepherd approve` (posted, or
stale).
`tests/contract.rs` also checks that the dashboard finds the state folder, and a PR's folder in it, by the CLI's rules
(`lib/state.sh`).

`tests/actions.rs` runs a PR's actions end to end: the keys, the workers (`show --json` from the fixtures, a fake CLI
for `delta`), the handover helper with the screen on a `TestBackend`, and fake programs (agent, `$SHELL`, `$EDITOR`,
`$PAGER`, `pbcopy`) that record their arguments, folder and stdin and exit with a chosen code, are killed, or can't
start: each time the dashboard draws again and says how the program ended. It snapshots the brief of a fixture PR.
`tests/pty.rs` runs the dashboard in a pseudo-terminal, its stderr through a process next to it in its group: `w`
hands the terminal to a fake shell in cooked mode, in a process group of its own that is the terminal's foreground
group, which reads a line typed there; the dashboard comes back and draws again; ctrl+c ends the shell, not the
dashboard nor the process next to it; a shell killed with echo and line editing off leaves the next one the terminal's
modes as they were; ctrl+z on the shell, then the shell goes on.

Render tests draw the fixtures with Ratatui's `TestBackend` and compare them with the `insta` snapshots in
`tests/snapshots/`. After a deliberate change to the screen, update them with `INSTA_UPDATE=always cargo test` (or
`cargo insta review`) and read the diff.
