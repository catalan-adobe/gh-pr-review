# gh-pr-review-dash

A terminal dashboard for [`gh pr-review`](../README.md). One screen lists every PR that involves you, grouped by
whose turn it is, with its loop label and a sparkline of blocking findings per round. A detail pane shows a PR's
overview, rounds (with each review rendered as Markdown), findings, threads and shepherd drafts.

It is a thin client: it reads `gh pr-review status --json` and `gh pr-review show <PR> --json` and computes nothing
about reviews itself. The design is in
[docs/superpowers/specs/2026-11-26-review-dashboard-design.md](../docs/superpowers/specs/2026-11-26-review-dashboard-design.md).

This is phase D1: read-only. Running rounds, asking an agent, jobs and the shepherd inbox come in D2 and D3.

## Install

From a clone of this repo:

```
cargo install --locked --path dash
```

Once it is published from the repo:

```
cargo install --locked --git https://github.com/catalan-adobe/gh-pr-review gh-pr-review-dash
```

`gh pr-review dash [options]` starts it: it runs `gh-pr-review-dash` from `PATH`, with `GH_PR_REVIEW_BIN` set to the
`gh-pr-review` script that started it (unless you set one), so the dashboard reads the same version of the CLI. Without
`gh-pr-review-dash` on `PATH` it says how to install it. `gh-pr-review-dash` also runs on its own.

Rust 1.88 or newer.

## Try it on fixtures

The dashboard can read JSON files instead of running the CLI, for development and demos:

```
cargo run -- --fixtures tests/fixtures            # from dash/
GH_PR_REVIEW_DASH_FIXTURES=tests/fixtures cargo run
cargo run -- --fixtures tests/fixtures/bad        # a schema 2 file: the error line
```

The fixtures are made up and anonymised, in the shapes the CLI prints: `status.json` is a `status --json --all`
view (so it lists a stale and an ignored PR), and each `show/<key>.json` a `show <PR> --json`.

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

On start it paints `status --json --cached` at once (the last run's result; nothing when there is none yet), then runs
`status --json` in the background. It refreshes again every `dash.refresh_minutes` and on `R`. A PR's detail comes from
`show <PR-URL> --json -u <account>` once the selection rests on it, one `show` at a time (the PR selected when one ends
is the next), as the account that listed the PR (without `-u` when gh stores no login for it: an environment token's,
which the active account uses). A refresh keeps each detail on screen, and the reader's place in it, while it is read
again (`⟳ updating` by the tabs); when that fails it stays, marked `✗ stale`, with the error on the message line. A
failed or invalid call shows an error line and keeps the last good data on screen. Each call has a deadline (15 s for
the cache, 180 s for `status`, 90 s for `show`): at the deadline, or when the dashboard quits, it is stopped with every
process it started. A `status` run that exits 1 because an account failed still prints its JSON: the dashboard shows it,
with the account marked `✗`. A file with another `"schema"` major version is refused with a message that names both
versions.

## Screen

- **Header:** accounts (a red `✗` on one that failed), when the data was generated, a refresh in progress, the count
  per group, and the filter.
- **List:** groups Your turn, Waiting on author, Ready to merge, Others, by the PR's turn; a superseded PR is in
  Others whatever its turn, as `status` lists it. Inside a group: Churning, Nit loop, Converging, Early, Unknown,
  Ready, New, In review, then superseded PRs (whatever their own label), stale ones and the rest, most recently
  updated first. A row: label symbol and name, `repo#N`, rounds, a sparkline of blocking findings per round (a gap for
  a Rethink round, `?` for an unknown count; green when the last value is lower than the first, red when not), flags
  (`⚑big,stuck`), `→ #N` for a superseded PR, and the title. Superseded and stale rows are dim.
- **Detail tabs:** 1 Overview, 2 Rounds (date, commit, commits since (`?` when unknown), approach, ready, counts, the
  round's loop label, mode, source; Enter shows the round's facts and review), 3 Findings (the last code review's:
  Open, New, Regressed, Later, Fixed, Declined; a dropped list says so), 4 Threads (open, outdated, then resolved
  folded), 5 Shepherd (the pending count).
- **Footer:** the keys, and on the right the review worktrees `gh pr-review gc` would clean up (`gc: 3 worktrees`;
  `?` when `status` could not tell; nothing when there are none), when there is room.
- **Layout:** 140 columns or more: list and detail side by side. 100 to 139: detail below the list. Less than 100
  columns or 24 rows: the list only; Enter opens the detail full screen and `esc` goes back.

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

## Keys

`?` shows the live keymap, `:` lists every action by name.

| Key | Does |
| --- | --- |
| `j` `k` `↓` `↑` | Next and previous row (in the detail: scroll, or the next round in Rounds) |
| `gg` `G` | First and last row |
| `ctrl+d` `ctrl+u` | Half a page down and up |
| `[` `]` | Previous and next group |
| `tab` `shift+tab` | Focus list ↔ detail |
| `1`–`5` | Detail tab |
| `h` `l` `←` `→` | Previous and next tab, in the detail |
| `enter` | Open the detail; in Rounds, the round's review; in Threads, fold resolved threads |
| `esc` | Back, close, clear the filter |
| `/` | Filter: fuzzy, over repo and number, title, author and label. Each word must match one field. fzf syntax works: `'exact`, `^prefix`, `!not` |
| `:` | Command palette |
| `?` | Help |
| `R` | Refresh now |
| `q` | Quit |

`ctrl+b`, `ctrl+a` and `ctrl+space` are never bound: they are the usual multiplexer prefixes.

## Config

The dashboard reads the `dash` section of `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`. The file is
optional and every key has a default. Keys for later phases (`max_jobs`, `agent`, `launcher`, `notify`) are ignored.

```json
{
  "dash": {
    "refresh_minutes": 5,
    "theme": { "mode": "auto", "accent": "cyan" },
    "keys": { "move_down": ["j", "down", "n"], "refresh": "ctrl+r" }
  }
}
```

| Key | Default | Does |
| --- | --- | --- |
| `refresh_minutes` | `5` | Minutes between background refreshes |
| `theme.mode` | `auto` | `dark`, `light`, or `auto` (`COLORFGBG`, else dark) |
| `theme.accent` | `cyan` | A color name, `#rrggbb`, or a 256-color index |
| `keys` | — | Action name → key or list of keys. An entry replaces the action's default keys; a key taken from another action moves |

Key syntax: `j`, `G`, `ctrl+d`, `alt+x`, `shift+tab`, `enter`, `esc`, `space`, `up`, `pageup`, `f5`; a sequence is
`gg` or `g g`.

Action names: `move_down`, `move_up`, `first`, `last`, `half_page_down`, `half_page_up`, `prev_group`,
`next_group`, `focus_next`, `focus_prev`, `tab_overview`, `tab_rounds`, `tab_findings`, `tab_threads`,
`tab_shepherd`, `prev_tab`, `next_tab`, `open`, `back`, `filter`, `palette`, `help`, `refresh`, `quit`. The names of
later actions (`run_round`, `preview`, `ask_agent`, `worktree`, `delta`, `edit_finding`, `shepherd`, `open_browser`,
`copy_url`, `mute`, `jobs`, `stop_job`, `inbox`, `approve_draft`, `edit_draft`, `reject_draft`) are accepted and
ignored until their phase ships.

## The JSON it reads

`gh pr-review status --json` and `gh pr-review show <PR> --json` are in `gh pr-review`: the main README describes them
in [Status](../README.md#status) and [One PR as JSON](../README.md#one-pr-as-json). This is what the dashboard reads
of them, field by field, as `src/model.rs` defines it. `tests/contract.rs` checks it against the CLI of the same
checkout (see [Development](#development)).

Rules for both commands:

- `"schema": 1` at the top. Another major version (`2`, `"2.0"`) is refused with a message that names both.
- Unknown fields are ignored. An unknown label, turn, status or state reads as a neutral value (`Other`), so
  additive changes do not break the dashboard. `null` reads as empty or absent.
- A count can be `null`: unknown. The dashboard shows it as `?` and never as 0.
- `status` exits 1 when an account failed, and still prints the JSON, the account with its error: the dashboard reads
  it. `show` prints nothing when it fails.

### `status --json`

The dashboard runs it without options (`--cached` too at start), so it lists neither bots, stale PRs nor ignored ones:
they are counted in `hidden`.

| Field | Type | The dashboard |
| --- | --- | --- |
| `schema` | `1` | checks the version |
| `generated_at` | RFC 3339 (with `--cached`, the last run's) | header: "refreshed 2m ago" |
| `accounts[]` | `{host, user, ok, error}`: `user` `null` when it can't be told, `error` `null` when `ok` | header; a red `✗` on `ok: false` |
| `hidden` | `{bots, stale, ignored}`, numbers (0 with `--all`) | "N PRs hidden" when the list is empty |
| `gc_candidates` | number, or `null` when it can't be told | footer: `gc: 3 worktrees`, `gc: ? worktrees` when `null` (never 0), nothing when 0 |
| `prs[]` | objects, below | the list |

Each PR:

| Field | Type | The dashboard |
| --- | --- | --- |
| `key` | `host/owner/repo#N`, unique, as GitHub spells the repo | identity, `repo#N`, the `show` argument with `url` |
| `url`, `title`, `author`, `account` | strings; `title` `null` on a field error (read as empty) | title, People; `show`'s URL and `-u` |
| `roles` | `author`, `reviewer`, `reviewed` | People |
| `draft` | bool | `draft` mark |
| `checks` | the last commit's check state in lowercase: `success`, `failure`, `error`, `pending`, `expected`; or `null` | Size line, colored |
| `size` | `{additions, deletions, files}`, each a number or `null` (a field GitHub answered with an error) | Size line, `?` for `null` |
| `created_at`, `updated_at` | RFC 3339 | Dates; the order inside a label |
| `turn` | `{who: me \| author \| merge \| others, reason}` | the group; Turn line |
| `label` | `ready`, `early`, `converging`, `nit-loop`, `churning`, `unknown`, `new`, `in-review`, `stale` (`--all` only) | the label: the loop label of `lib/loop.jq` for a PR with rounds. A superseded PR keeps its own |
| `flags` | `approach-stuck`, `too-big`, `ignored` (`--all` only), any string | flags |
| `rounds[]` | one per round, oldest first, below | the sparkline; the Rounds tab until `show` loads |
| `threads` | `{open, outdated_unresolved, resolved}` | Threads line |
| `superseded_by`, `restart_of` | a PR key or `null` | `→ #N`, a dim row in Others; Replaced and Restart lines |
| `worktree` | path or `null` | Worktree line |
| `shepherd_pending` | number (0 until the shepherd ships) | Shepherd line and tab |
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
| `decision` | as `loop_check` above; for a PR without rounds `label` is `null` and `next_round` 1 | the loop label of each round (`labels`) |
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

## Development

```
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

`tests/contract.rs` checks the JSON contract against the real CLI: `tests/contract.sh <dir>` runs `status --json` (every
label, three accounts, one failed; hidden bots, stale and ignored PRs; `gc_candidates` a number and `null`; field errors
(a size count, a title, a date or `draft` `null` in one PR each); a PR superseded by its restart; `--all` and
`--cached`) and `show --json` from the `gh-pr-review` script of this checkout, against the stub `gh` of
`tests/status.sh` and `tests/show.sh` (`tests/lib/status-stub.sh` and `tests/lib/show-stub.sh`, which those tests source
too), and writes what they print into `<dir>`. The test reads each file with the model and checks the fields the
dashboard shows, that the labels the CLI prints are the ones the `label` row above documents, and that the fixtures'
objects have the keys the CLI prints. It needs bash, jq and the repo around `dash/`; without them `cargo test` skips it,
unless `GH_PR_REVIEW_DASH_CONTRACT=require`, as CI's dash job sets.

Render tests draw the fixtures with Ratatui's `TestBackend` and compare them with the `insta` snapshots in
`tests/snapshots/`. After a deliberate change to the screen, update them with `INSTA_UPDATE=always cargo test` (or
`cargo insta review`) and read the diff.
