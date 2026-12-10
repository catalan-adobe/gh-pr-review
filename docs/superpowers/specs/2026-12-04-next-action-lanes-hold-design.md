# Next action, lanes and on hold: design

Date: 2026-12-04. Status: drafted in conversation, decisions below agreed. The doc itself still needs a read.

Builds on [the review dashboard](2026-11-26-review-dashboard-design.md) and on `status`'s turn rules
([review tracking](2026-11-26-review-tracking-design.md), phase 4).

## Why

With a dozen PRs or more, the dashboard is informative but hard to work from. Three problems:

- **"Your turn" is unreliable.** The turn rule asks "did anything happen after your last push?", and a review round
  counts, whoever ran it. On my own PRs I run the rounds myself, so the same situation lands in "Your turn" or in
  "Others" depending only on whether my last move was a push or a round: two PRs, both Ready with 2 blocking, one in
  each group. On a recent day, 6 of the 7 "Your turn" rows were there only because a round of mine had ended.
- **"Others" hides limbo.** "Waiting on others" was shown for 7 of my PRs that nobody was asked to review. Nobody was
  waiting on them: the next move, finding a reviewer, was mine, and the model had no name for it.
- **No way to say "later".** A PR I care about but can't work on now either takes a row among the urgent ones, or is
  muted (`x`) and gone, or goes stale after 30 days and is hidden.

"Whose turn" fits two people trading moves. My own PRs follow another flow: the AI review loop, a hand-off, a
person's review, the merge. The PRs also belong to workstreams that cross repos (a feature built in two repos, a
proxy split in four PRs), which no view shows.

## Goal

- Each PR gets a **next action**: a stage (NOW, HAND, WAIT) and a short verb ("Fix 4 findings", "Find a reviewer",
  "Waiting on mira · 2d"), computed by the CLI.
- The dashboard lists PRs **by repository** by default, each row with a colored stage cell.
- **Lanes**: named groups I define (a project, a feature) that hold PRs from any repo, one lane per PR. A second view
  lists PRs by lane. PRs are moved between lanes with a key, and later by dragging them with the mouse.
- **On hold**: a mark I put on any PR, or on a whole lane. A held PR stays visible, in an ON HOLD group at the bottom
  of both views, and is never hidden as stale.
- **CLI commands** for holds and lanes, for scripts: the dashboard is not the only way in.

Success test:

- A PR whose last event is my own round, Ready, is not NOW.
- A PR of mine that the AI loop calls Ready, with no reviewer requested and no approval, is HAND.
- A PR on hold whose last update is 60 days old is listed (in ON HOLD), and the shepherd drafts nothing for it.
- Moving a PR to a lane moves it out of the lane it was in, in one config edit.
- At 80 columns, a row still shows the stage cell, the number and the verb.
- Putting a lane on hold holds every PR in it, and those added to it later; taking it off leaves the PRs held on their
  own still held.
- `gh pr-review hold` and `gh pr-review lane` make the same edits as `H` and `L`, and a dashboard and a script editing
  the config at the same time lose no edit.

Out of scope:

- An automatic "parked" stage. Drafts and quiet PRs keep their computed stage, with their age dimmed; parking is my
  choice (on hold), hiding is mute or stale, as today.
- A PR in several lanes.
- Lane suggestions (from title prefixes, restart and supersede links). Possible later.
- Kanban columns side by side.

## Decisions taken in conversation

- **Three stages:** NOW (my move, now), HAND (my move, a hand-off: find a reviewer, ask again, mark ready), WAIT
  (someone else's move). No PARKED stage.
- **Default view by repository**, the stage a cell on each row, not a sub-section. The repository is the top level.
- **Lanes are a second view**, switched with one key. One lane per PR.
- **On hold is a top-level group**, at the bottom, in both views. A held PR keeps its computed stage in its cell.
- **Holds and lanes live in the CLI's config file**, so `status` (stale), the shepherd and `--md` see them. The
  dashboard edits them in place, as it edits `ignore` and `dash.model`.
- **A lane can be on hold**, as a whole.
- **CLI commands** for holds and lanes: `gh pr-review hold` and `gh pr-review lane`.
- **`turn` stays** in the JSON for now (see [Open questions](#open-questions)).
- **Keyboard first.** Every move has a key; mouse dragging comes last, in the lane view only.

## The next action (CLI)

### Shape

Each PR of `status --json` gets a `next` field, next to `turn`, which stays as it is for the shepherd and the scripts
that read it:

```json
"next": {"stage": "now", "action": "fix-findings", "text": "Fix 4 findings (round 2)", "since": "2026-12-04T10:33:00Z"}
```

`stage` is `now`, `hand` or `wait`. `action` is a stable name from the tables below, for tests and filters. `text` is
what the row shows. `since` is when the PR entered this stage, as well as the data tells it (the event that decided
the rule: the push, the round, the review, the request), or `null`.

The schema stays 1: the field is new, nothing changes meaning.

### Facts

The rules read the facts `status_turn` reads, with three changes:

- **My own rounds are not activity.** A round whose `reviewer` is me is not "something after my last push" on my own
  PR. Its findings still count, through the round rules.
- **Threads waiting on me.** The query gets each review thread's first and last comment authors
  (`comments(first: 1)` and `comments(last: 1)`, `author { __typename login }`). A thread waits on me when it is
  neither resolved nor outdated, its last comment is by a person other than me (not a bot), and it is on my PR or I
  started it.
- **Each person's standing opinion.** Per reviewer, their latest approval or change request (a dismissal clears it),
  as `opinion` is told for me today.

"My last push" stays the last commit's committer date, as today. A round "after my last push" is one whose
`head_sha` is the PR's head (a push that lands while a round runs is not reviewed by it, though the round posts after
it); without either SHA, one posted after the last push. `since` is never before the PR's creation.

### My PRs

The first rule that holds decides:

| # | When | Stage | Action, text |
| --- | --- | --- | --- |
| 1 | checks fail (`failure`, `error`) | NOW | `fix-checks` "Fix the checks" |
| 1b | approved, a draft | HAND | `mark-ready` "Mark ready for review" |
| 2 | approved (`reviewDecision` APPROVED), checks green or none | NOW | `merge` "Merge" |
| 3 | approved, checks pending | WAIT | `checks` "Checks running" |
| 4 | a person reviewed or commented after my last push | NOW | `answer` "Answer \<login>" |
| 5 | threads wait on me | NOW | `threads` "Answer N threads" |
| 6 | a person's change request stands, I pushed since, they are not requested again | HAND | `ask-again` "Ask \<login> to review again" |
| 6b | the last round is after my last push and skipped the code review (Rethink) | NOW | `rethink` "Rethink the approach (round R)" |
| 7 | the last round is after my last push, has open blockers, and the label is not Ready | NOW | `fix-findings` "Fix N findings (round R)" |
| 8 | the last round did not review the head, and the label is not Ready | NOW | `round` "Run round R+1", or `loop-stop` with the loop check's suggestion when it stops the next round |
| 9 | reviewers are requested (people or teams other than me) | WAIT | `review` "Waiting on \<logins>" |
| 10 | draft, label Ready | HAND | `mark-ready` "Mark ready for review" |
| 11 | draft | NOW | `draft` "Finish the draft" |
| 12 | anything else | HAND | `find-reviewer` "Find a reviewer" |

Rule 12 is the limbo PR: Ready by the AI loop, or not reviewed yet, and nobody asked.

### Other people's PRs

| # | When | Stage | Action, text |
| --- | --- | --- | --- |
| 1 | my review is requested, and I haven't reviewed since the last push or it was requested again since my last review | NOW | `review` "Review" (or "Review again") |
| 2 | my change request stands, and the author pushed since | NOW | `review-again` "Review again" |
| 2b | I reviewed an earlier commit any other way (a comment, an approval, a Ready round), and the author pushed since | NOW | `review-again` "Review again" |
| 3 | threads wait on me | NOW | `threads` "Answer N threads" |
| 4 | my change request stands, or my last round left open blockers (not Ready) | WAIT | `author` "On \<author>: you asked for changes" |
| 5 | approved | WAIT | `author-merge` "\<author> to merge" |
| 6 | reviewers are requested (people or teams other than me) | WAIT | `review` "Waiting on \<logins>" |
| 7 | anything else | WAIT | `others` "Waiting on others" |

### On hold and lanes in `status`

Each PR gets `hold` and `lane` (the lane's name or `null`), from the config. `hold` is `null`, or `{note, since, lane}`:
`lane` is `null` when the PR itself is held, the lane's name when it is held because its lane is (a PR held both ways
shows its own hold). The output gets `lanes`: `[{name, hold}]`, in the config's order, empty ones too (the dashboard
shows them as drop targets), `hold` being the lane's `{note, since}` or `null`.

A held PR is never hidden as stale: `status_hide` skips the stale test for it. Muting still hides it. The shepherd
leaves held PRs out of its candidates.

The table and `--md` replace the TURN column with NEXT (`now`, `hand`, `wait`, or `hold` for a held PR) and show the
verb on the `↳` line. `--short` counts NOW rows that are not on hold, merging aside (`⚑`), and `merge` actions
(`✓`), instead of `turn.who`. The rows are ordered by stage (NOW, HAND, WAIT), then as before; a superseded PR last.

## The config

Two new keys in `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`:

```json
{
  "hold": [
    {"pr": "github.com/acme/widgets#813", "note": "after the storage migration", "since": "2026-12-04"}
  ],
  "lanes": [
    {"name": "Storage v2", "prs": ["github.com/acme/widgets#823", "ghe.example.com/core/api#41"]},
    {"name": "Proxy", "prs": [], "hold": {"note": "after the Q1 freeze", "since": "2026-12-04"}}
  ]
}
```

- Keys are full PR keys (`host/owner/repo#N`), compared in lowercase, as `status` prints them. Unlike `ignore`, no
  patterns: a hold or a lane names PRs.
- `note` is optional; `since` is the day the hold was set, for the dashboard.
- `lanes` is a list, so the order is mine. A lane name is unique, compared in lowercase. A lane's `hold` is optional,
  as a PR's.
- A PR in two lanes (an edit by hand): the first lane wins, and `status` says so on stderr.
- Entries of merged or closed PRs stay. They cost nothing, and a lane could later count its merged PRs. `gc` may prune
  them in a later change.

The dashboard writes them as it writes `ignore` (`ignore.rs`, `config_edit.rs`): only the changed value, under the
file's lock, the rest of the text byte for byte. Moving a PR to a lane removes it from every other lane in the same
edit.

## CLI commands

```
gh pr-review hold [--json]                        # list the holds: PRs, then lanes
gh pr-review hold <PR>... [--note <text>]         # put PRs on hold (a new note replaces the old one)
gh pr-review unhold <PR>...
gh pr-review lane [--json]                        # list the lanes, in order, with their PRs and holds
gh pr-review lane set <name> <PR>...              # move PRs to the lane, made when missing (at the end)
gh pr-review lane new <name>                      # an empty lane (a target in the dashboard's lane view)
gh pr-review lane unset <PR>...                   # take PRs out of their lane
gh pr-review lane rename <name> <new-name>
gh pr-review lane delete <name>                   # its PRs go to no lane
gh pr-review lane move <name> <position>          # 1 is first
gh pr-review lane hold <name> [--note <text>]
gh pr-review lane unhold <name>
```

- `<PR>` is what the other commands take (a PR URL, or a number inside a clone), or a key as `status` prints it
  (`host/owner/repo#N`). It is stored as the key, so no GitHub call is needed when a key or URL is given.
- A lane name is matched in any case; `set` on a name that differs only in case uses the existing lane.
- Each command is one edit of the config and prints what changed (`On hold: github.com/acme/widgets#813`), or that
  nothing did. It exits 0 either way, 2 on a usage error, 1 when the config can't be read or written.

**One way to edit the config.** The dashboard's edits keep the rest of the file byte for byte and hold an flock(2) on
`.config.json.lock`, which two dashboards share. The commands need both, and Bash and jq give neither: macOS has no
`flock` command, and a jq rewrite would reformat a file I may have written by hand. The commands therefore run the
dashboard's binary for the edit, its subcommand `gh-pr-review-dash config-edit <op> …` (src/organize.rs), so one implementation
edits the config whoever asks. The CLI already installs that binary (`gh pr-review dash --install`); a command that
finds none installs it first, as `dash` does. The dashboard itself keeps calling its edit code directly, not the CLI.

## The dashboard

### By repository (the default view)

```
 widgets  acme                         ●1 NOW  ●2 HAND  ●1 WAIT
   NOW   #823  Fix 4 findings (r2)       Storage: route writes through…
   HAND  #819  Find a reviewer           Storage: local cache for…
   HAND  #815  Ask mira to review again  Fix the retry budget
   WAIT  #812  On dev-lee · 2d           fix(api): a run is not…
 api  core  (ghe.example.com)          ●1 HAND
   …
 ON HOLD                               2
   HAND  widgets #813  after the storage migration    Old exporter
```

- One header per repository: its name, owner (and host when not github.com), and a count per stage.
- Repositories are ordered by their most urgent row (a NOW first, then HAND, then WAIT), then by their most recent
  update (of any of their PRs, not only the most urgent one). Rows in a repository: NOW, HAND, WAIT, then the most recent update first.
- The stage cell is colored and carries its name (NOW, HAND, WAIT), so `NO_COLOR` and `--ascii` keep the meaning.
  The verb replaces the turn's reason. The label, sparkline, rounds and flags move behind a toggle (`i`) and stay in
  the detail; the row is for "what next".
- The age of a draft or of a PR whose `since` is older than a week shows dimmed after the verb.
- A group folds with `z` (its header shows the counts). Folds are remembered for the session.
- ON HOLD is last, folded or not, with each PR's stage cell and its note (for a PR of a held lane, the lane's name
  and the lane's note).
- The header line counts NOW, HAND, WAIT and HOLD over everything listed.

### By lane

`v` switches between the repository view and the lane view.

```
 Storage v2                            ●1 NOW  ●1 HAND
   NOW   widgets #823  Fix 4 findings (r2)    Storage: route writes…
   HAND  api #41       Find a reviewer        Storage: the API side…
 Proxy                                 —
 NO LANE                               ●2 HAND  ●1 WAIT
   …
 ON HOLD                               2
```

- Lanes in the config's order, then NO LANE, then ON HOLD. An empty lane shows, as a target.
- A row shows the repository before the number, since a lane crosses repositories.
- A held PR is in ON HOLD only, not in its lane, so each PR appears once in each view.
- A held lane moves to ON HOLD as a whole: ON HOLD lists the held lanes first, each a sub-header with its PRs under it,
  then the PRs held on their own.

### Keys

| Key | Does |
| --- | --- |
| `v` | Repository view ↔ lane view |
| `z` | Fold or unfold the group under the cursor |
| `[` `]` | Previous and next group (as today) |
| `H` | Put the selected PR on hold, with an optional one-line note; on a held PR, take it off hold. On a lane's header (lane view): the same for the lane. On a PR held through its lane: says so, and offers to take the lane off hold |
| `L` | Move the selected PR to a lane: a fuzzy picker of the lanes, "No lane" and "New lane…" |
| `:lanes` | Rename, delete and reorder lanes (deleting a lane sends its PRs to NO LANE) |
| `i` | Show or hide the label, creator, sparkline, rounds and flags on each row |

`/` also matches the stage, the verb and the lane's name.

Each edit runs in a worker, as `x` does, and refreshes after a change.

### Activity on a held PR

A held PR stays held. One rule marks a row unread, held or not (`turn_reads.rs`): a NOW stage whose next action (or
its since, its head commit, or my turn's event) changed since I last opened it. The acknowledgment is one token per
PR, `"<next.action> <next.since> <head> <turn.event>"` (`head`: the PR's head commit, `headRefOid`, in each PR of
`status --json`; the parts missing left out: `since` when it is `null`, a change of action is news, the same one
again is not; `head` from an older CLI; `turn.event` when it isn't my turn); opening the detail acknowledges the
current token. Holding changes none of them (`status_turn` reads the PR's facts; the hold is added after), so putting
a PR on hold or taking it off reads nothing and lights nothing, whether through `H`, the CLI or a lane. A second
request on the same commit is a new since; a push on a standing request is a new head (a review is dated by its
request, so its since stays; and the turn may have no event of mine, e.g. another reviewer approved): a new token,
unread, held or not. A refresh forgets a token when the stage leaves NOW. With an older CLI (no `next`), the token is
the turn's event (`turn.event`), as before. Tokens saved before (by `turn.event`) mismatch once: one dot per
PR, until opened.

### Mouse (last phase)

In the lane view only: drag a row onto a lane header (or NO LANE) to move it there, a marker under the target header
while dragging, the same edit as `L`. Mouse capture is on in the lane view and off in the repository view, so text can
be selected there; `:mouse off` turns it off everywhere. Clicks select rows; the wheel scrolls.

## Phases

Each is one PR, with a dashboard version bump when it changes `dash/`.

1. **CLI: next action.** `next` in `status --json`, the thread authors in the query, my own rounds out of activity,
   NEXT in the table and `--md`, `--short` on NOW. Tests in `tests/status.sh`.
2. **CLI: hold and lanes.** The config keys, `hold`, `lane` and `lanes` in the output, held PRs and lanes never
   stale, the shepherd skipping them; the `config-edit` subcommand in the dashboard's binary, and the `hold`, `unhold`
   and `lane` commands on it (a dashboard version bump). Tests in `tests/status.sh`, `tests/shepherd.sh`, a new
   `tests/hold-lane.sh`, and Rust tests for `config-edit`.
3. **Dashboard: repository view.** Grouping, stage cells, ON HOLD, `H`, `z`, `i`, header counts. Fixtures and
   snapshots updated.
4. **Dashboard: lanes.** The lane view, `v`, `L`, `:lanes`.
5. **Dashboard: mouse.** Dragging in the lane view.

## Verification

- Phase 1: a fixture per rule of both tables, the rows above as expected output, and the two PRs of "Why" (same
  state, round last vs push last) both HAND or both NOW, never split.
- Phase 2: a held PR older than the stale days is listed without `--all`, and so is a PR of a held lane; a PR in two
  lanes is in the first, with a warning; the shepherd's candidates skip both; each command's edit keeps the rest of a
  hand-written config byte for byte; a command and a dashboard editing at once lose no edit.
- Phases 3 to 5: render snapshots at 80 and 160 columns, `NO_COLOR` and `--ascii`; a config edit test per key (`H`,
  `L`, `:lanes`) that keeps the rest of the file byte for byte, and a concurrent-edit test as for `ignore`.
- By hand: a week of my own PRs, checking each NOW is really mine to do now.

## Risks

- **Rules that guess wrong.** The tables are first guesses. `action` names let me count them on real data and adjust,
  and the detail pane should say which rule decided ("why").
- **Query cost.** Two comment authors per thread, for up to 100 threads per PR: more data per call. Measure it on the
  largest account before keeping `last: 1` and `first: 1`.
- **Two views to keep in sync.** Both are the same rows grouped two ways; the grouping must be the only difference.
- **The CLI needs the dashboard's binary to edit.** A machine without a release for its platform and without cargo
  can't run `hold` or `lane`. Today that is the case for `dash` too; reading (`status`) never needs the binary.

## Open questions

- **Retire `turn`?** Not decided. For now it stays: the shepherd reads it, and so may scripts, and it costs nothing.
  Moving the shepherd's rules to `next` is its own change, after phase 2; removing `turn` would then be a schema 2
  change, decided on what still reads it.
- **`since` for a review request.** Not decided. The age of a WAIT ("Waiting on mira · 2d") is what tells me when to
  nudge, so it should be right. Proposal: phase 1 fetches each PR's last review requests
  (`timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 10)`, with `createdAt` and `requestedReviewer`), measured
  with the thread authors (see [Risks](#risks)), and falls back to the last push when that costs too much.
