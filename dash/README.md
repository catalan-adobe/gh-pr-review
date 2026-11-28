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

`gh pr-review dash` will start it. Until that subcommand ships, run `gh-pr-review-dash` directly.

Rust 1.88 or newer.

## Try it on fixtures

`status --json` and `show --json` are not in `gh pr-review` yet. The dashboard can read synthetic JSON instead:

```
cargo run -- --fixtures tests/fixtures            # from dash/
GH_PR_REVIEW_DASH_FIXTURES=tests/fixtures cargo run
cargo run -- --fixtures tests/fixtures/bad        # a schema 2 file: the error line
```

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
| `GH_PR_REVIEW_BIN` | The CLI to run. Default `gh pr-review`. A path to the script, or a command line |
| `NO_COLOR` | No colors. Symbols, bold and dim still carry the meaning |
| `XDG_CONFIG_HOME` | Where the config lives (below) |

On start it paints `status --json --cached` at once, then runs `status --json` in the background. It refreshes again
every `dash.refresh_minutes` and on `R`. A PR's detail comes from `show <PR-URL> --json` once the selection rests on
it. A failed or invalid call shows an error line and keeps the last good data on screen. A file with another
`"schema"` major version is refused with a message that names both versions.

## Screen

- **Header:** accounts (a red `✗` on one that failed), when the data was generated, a refresh in progress, the count
  per group, and the filter.
- **List:** groups Your turn, Waiting on author, Ready to merge, Others. Inside a group: Churning, Nit loop,
  Converging, Early, Unknown, Ready, New, then the rest, most recently updated first. A row: label symbol and name,
  `repo#N`, rounds, a sparkline of blocking findings per round (a gap for a Rethink round, `?` for an unknown count;
  green when the last value is lower than the first, red when not), flags (`⚑big,stuck,threads`), `→ #N` for a
  superseded PR, and the title. Superseded and stale rows are dim.
- **Detail tabs:** 1 Overview, 2 Rounds (date, commit, commits since, approach, ready, counts, the round's loop
  label, mode, source; Enter shows the round's facts and review), 3 Findings (the last code review's: Open, New,
  Regressed, Later, Fixed, Declined; a dropped list says so), 4 Threads (open, outdated, then resolved folded),
  5 Shepherd (the pending count).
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

Phase 4 of [review tracking](../docs/superpowers/specs/2026-11-26-review-tracking-design.md) implements
`status --json` and `show <PR> --json`. This is what the dashboard reads, field by field, as `src/model.rs` defines
it. The fixtures in `tests/fixtures/` follow it; their round records have the shape that `gh pr-review rounds <PR>
--json` prints, anonymised.

Rules for both commands:

- `"schema": 1` at the top. Another major version (`2`, `"2.0"`) is refused with a message that names both.
- Unknown fields are ignored. An unknown label, turn, status or state reads as a neutral value (`Other`), so
  additive changes do not break the dashboard. `null` reads as empty or absent.
- A count can be `null`: unknown. The dashboard shows it as `?` and never as 0.

### `status --json`

| Field | Type | The dashboard |
| --- | --- | --- |
| `schema` | `1` | checks the version |
| `generated_at` | RFC 3339 | header: "refreshed 2m ago" |
| `accounts[]` | `{host, user, ok, error}` | header; a red `✗` on `ok: false`, with `error` |
| `hidden` | `{bots, stale, ignored}` | "N PRs hidden" when the list is empty |
| `gc_candidates` | number | read; shown from D2 |
| `prs[]` | objects, below | the list |

Each PR:

| Field | Type | The dashboard |
| --- | --- | --- |
| `key` | `host/owner/repo#N`, unique | identity, `repo#N`, the `show` argument with `url` |
| `url`, `title`, `author`, `account` | strings | title, People, the `show` argument |
| `roles` | `["author" \| "reviewer" …]` | People |
| `draft` | bool | `draft` mark |
| `checks` | `success`, `failure`, `error`, other (pending) | Size line, colored |
| `size` | `{additions, deletions, files}` | Size line |
| `created_at`, `updated_at` | RFC 3339 | Dates; the order inside a label |
| `turn` | `{who: me \| author \| merge \| others, reason}` | the group; Turn line |
| `label` | `ready`, `early`, `converging`, `nit-loop`, `churning`, `unknown`, `new`, `in-review`, `stale`, `superseded` | the label: the loop label of `lib/loop.jq` (`loop_check.label`) for a PR with rounds |
| `flags` | `approach-stuck`, `too-big`, `threads-stale`, any string | flags |
| `rounds[]` | one per round, oldest first, below | the sparkline; the Rounds tab until `show` loads |
| `threads` | `{open, outdated_unresolved, resolved}` | Threads line |
| `restart_of`, `superseded_by` | a PR key or `null` | Restart and Replaced lines, `→ #N`, dim row |
| `worktree` | path or `null` | Worktree line |
| `shepherd_pending` | number | Shepherd line and tab |
| `loop_check` | the object `gh pr-review <PR> --check --json` prints, or `null` | Check line (when not `run`) and Next line |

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
| `key` | the PR key | matched to the list |
| `description` | Markdown or `null` | Overview |
| `rounds[]` | round records, oldest first, below | Rounds and Findings tabs, a round's review |
| `decision` | as `loop_check` above | the loop label of each round (`labels`) |
| `ignored[]` | `{login, association}` | "Ignored: N generated reviews by …" under the Rounds table |
| `threads[]` | `{path, line, state: open \| outdated \| resolved, author, comments, body}` | Threads tab |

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
| `body` | Markdown | the round's review. Added by `show`: the posted review (`posted.md`, else GitHub), without gh-pr-review's HTML comment markers |
| `commits_since` | number | `+c` column. Added by `show`: the commits since the previous round |
| `model`, `review_id`, `base_sha`, `previous_head_sha`, `decision`, `preview`, `last_ids`, `pr` | | read or ignored, not shown in D1 |

A finding: `id`, `severity` (`critical`, `important`, `minor`), `status` (`new`, `open`, `fixed`, `declined`,
`regressed`; another value is listed under Other), `first_round`, `in_delta`, `file`, `line`, `title` (may be
missing: a marker leaves out a title its review does not show as is), and `unverified` (carried, not re-checked).
The Findings tab groups them Open, New, Regressed, Later, Fixed, Declined.

The two commands must agree: a PR's `rounds[]` in `status` and the records in `show` have the same rounds and the
same blocking counts (a test checks the fixtures).

## Development

```
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

Render tests draw the fixtures with Ratatui's `TestBackend` and compare them with the `insta` snapshots in
`tests/snapshots/`. After a deliberate change to the screen, update them with `INSTA_UPDATE=always cargo test` (or
`cargo insta review`) and read the diff.
