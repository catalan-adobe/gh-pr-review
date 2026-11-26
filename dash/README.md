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
  Converging, Early, Ready, New, then the rest, most recently updated first. A row: label symbol and name, `repo#N`,
  rounds, a sparkline of blocking findings per round (a gap for a Rethink round; green when the last value is lower
  than the first, red when not), flags (`⚑big,stuck,threads`), `→ #N` for a superseded PR, and the title.
  Superseded and stale rows are dim.
- **Detail tabs:** 1 Overview, 2 Rounds (Enter shows the round's review), 3 Findings (Open, New, Regressed, Later,
  Fixed, Declined), 4 Threads (open, outdated, then resolved folded), 5 Shepherd (the pending count).
- **Layout:** 140 columns or more: list and detail side by side. 100 to 139: detail below the list. Less than 100
  columns or 24 rows: the list only; Enter opens the detail full screen and `esc` goes back.

| Label | Symbol | ASCII | Color |
| --- | --- | --- | --- |
| Ready | `✓` | `+` | green |
| Converging | `○` | `o` | cyan |
| Early | `◐` | `-` | gray |
| Nit loop | `◆` | `~` | yellow |
| Churning | `●` | `!` | red |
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

`status --json` and `show <PR> --json` carry `"schema": 1`. Unknown fields are ignored and unknown labels or turns
fall back to a neutral value, so additive changes on the CLI side do not break the dashboard. The fixtures in
`tests/fixtures/` are the reference for the shape:

- `status.json`: `generated_at`, `accounts[]` (`host`, `user`, `ok`, `error`), `hidden`, `gc_candidates`, and
  `prs[]` with `key`, `url`, `title`, `author`, `account`, `roles`, `draft`, `checks`, `size`, `created_at`,
  `updated_at`, `turn` (`who`: `me`, `author`, `merge`, `others`; `reason`), `label` (`ready`, `early`,
  `converging`, `nit-loop`, `churning`, `new`, `in-review`, `stale`, `superseded`), `flags`, `rounds[]` (`round`,
  `at`, `head`, `approach`, `ready`, `critical`, `important`, `minor`, `blocking`, `source`; `blocking` is `null`
  for a Rethink round), `threads`, `restart_of`, `superseded_by`, `worktree`, `shepherd_pending`, `loop_check`
  (`decision`, `diagnosis`).
- `show/<key>.json`: `key`, `description` (Markdown), `rounds[]` (the round record: `round`, `source`, `mode`,
  `posted_at`, `head_sha`, `commits_since`, `approach`, `ready`, `decision`, the counts, `findings[]` with `id`,
  `severity`, `status`, `first_round`, `file`, `line`, `title`, `later[]`, and `body`, the posted Markdown), and
  `threads[]` (`path`, `line`, `state`: `open`, `outdated`, `resolved`; `author`, `comments`, `body`).

## Development

```
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

Render tests draw the fixtures with Ratatui's `TestBackend` and compare them with the `insta` snapshots in
`tests/snapshots/`. After a deliberate change to the screen, update them with `INSTA_UPDATE=always cargo test` (or
`cargo insta review`) and read the diff.
