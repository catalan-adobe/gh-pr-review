# The status subcommand's rules: each PR's label, whose turn it is, its round summaries, and the table.
# Load with: jq -L "$LIB_DIR" 'include "loop"; include "records"; include "status"; …'. It includes neither: jq 1.8
# fails on a module whose included module's functions call each other, so the caller gives status_pr the loop check
# (status_loop in lib/status.sh).

# A GraphQL actor as a REST user, {login, type}: a bot's login ends in [bot], as the REST API gives it.
def status_user:
  if . == null then null
  else {login: (if .__typename == "Bot" and (.login | endswith("[bot]") | not) then .login + "[bot]" else .login end),
    type: (if .__typename == "Bot" then "Bot" else "User" end)}
  end;

def status_bot: . != null and (.type == "Bot" or (.login // "" | endswith("[bot]")));

# A person other than $login: not a bot, not GitHub's deleted-account placeholder.
def status_other($login):
  . != null and (status_bot | not) and (.login // "") != "" and .login != "ghost" and .login != $login;

# A GraphQL review as fetch_reviews gives it (GitHub's REST review object), for round_records.
def status_review:
  {id: (.fullDatabaseId | if type == "string" then tonumber else . end), body, state, commit_id: .commit.oid,
    submitted_at: .submittedAt, author_association: .authorAssociation, user: (.author | status_user)};

# A round record in short, as status --json lists it.
def status_round:
  {round, at: .posted_at, head: (.head_sha | if type == "string" then .[0:7] else null end), approach, ready,
    code_review: (.code_review != false), critical: .counts.critical, important: .counts.important,
    minor: .counts.minor, blocking: .counts.open_blocking, source};

# The PR's reviews (not pending) and comments, in GitHub's REST shape: what lifts_stop and the turn read.
def status_reviews: [.reviews[] | select(.state != "PENDING")];
def status_comments: [.node.comments.nodes[]? | {created_at: .createdAt, body, user: (.author | status_user)}];
def status_author: .node.author | status_user | .login // "ghost";
def status_size: {lines: (.additions + .deletions), files: .changedFiles};

def status_plural($n; $word): "\($n) \($word)\(if $n == 1 then "" else "s" end)";

# Whose turn it is, {who, reason}, from the facts status_pr gathers. The first rule that holds wins: my PR's failing
# checks; Ready and approved; my requested review not given since the last push; a review or comment by someone else
# on my PR since my last push; my review since the last push, when my change request stands or my round since the push
# left open blockers. "My review" is my latest one, whatever its state; my change request stands while it is my latest
# approval or change request (a comment after it leaves it, a dismissal clears it), as GitHub counts it. A gh-pr-review
# round is a review, whoever posted it. The last push is the last commit's date.
def status_turn:
  . as $f
  | ($f.rounds | map(select((.reviewer // "") == $f.me)) | last) as $myround
  | (($f.my.submitted_at // "") > $f.push) as $reviewed
  | if $f.mine and ($f.checks == "failure" or $f.checks == "error") then {who: "me", reason: "checks fail"}
  elif $f.label == "ready" and $f.decision == "APPROVED" then
    {who: "merge", reason: ((if $f.approvers == [] then "approved" else "approved by \($f.approvers | join(", "))" end)
      + (if $f.checks == "success" then " · checks green" else "" end))}
  elif $f.requested and ($reviewed | not) then
    {who: "me", reason: (if $f.my == null then "review requested" else "review requested again after a push" end)}
  elif $f.mine and $f.activity != null then {who: "me", reason: "\($f.activity.what) after your last push"}
  elif $reviewed and $f.opinion.state == "CHANGES_REQUESTED" then
    {who: "author", reason: ("you asked for changes"
      + (if $myround != null and $myround.review_id == $f.opinion.id then " in round \($myround.round)" else "" end))}
  elif $reviewed and $myround != null and ($myround.posted_at // "") > $f.push
    and ($myround.counts.open_blocking // 0) > 0 then
    {who: "author",
      reason: "you left \(status_plural($myround.counts.open_blocking; "open finding")) in round \($myround.round)"}
  elif $f.waiting != [] then {who: "others", reason: "waiting on a review from \($f.waiting | join(", "))"}
  elif $f.draft then {who: "others", reason: "draft"}
  else {who: "others", reason: "waiting on others"}
  end;

# One PR of status --json, and why it is hidden ("bots", "stale" or null): {hide, pr}. In: {node (the GraphQL PR),
# roles, reviews (status_review's shape), records (round_records), loop (loop_decide), worktree}. The key is show's:
# $keyhost (host_key of the host), GitHub's owner/repo, and the number. $time and $stale in seconds.
def status_pr($keyhost; $me; $time; $stale):
  .node as $n | .records as $records | .loop as $loop
  | ($n.author | status_user) as $author
  | status_author as $login
  | ($n.commits.nodes[0].commit // {}) as $commit
  | ($commit.statusCheckRollup.state | if type == "string" then ascii_downcase else null end) as $checks
  | status_reviews as $reviews
  | status_comments as $comments
  | ($time - ($n.updatedAt | fromdateiso8601)) as $idle
  | (if $author | status_bot then "bots" elif $idle > $stale then "stale" else null end) as $hide
  | (if $records != [] then $loop.label // "in-review"
    elif any($reviews[]; .user | status_other($login)) then "in-review"
    else "new" end) as $label
  | ($commit.committedDate // "") as $push
  | {hide: $hide, body: ($n.body // ""), pr: {
    key: "\($keyhost)/\($n.repository.nameWithOwner)#\($n.number)", url: $n.url, title: $n.title, author: $login,
    account: $me,
    roles: .roles, draft: $n.isDraft, checks: $checks,
    size: {additions: $n.additions, deletions: $n.deletions, files: $n.changedFiles},
    created_at: $n.createdAt, updated_at: $n.updatedAt,
    turn: (if $hide == "stale" then {who: "others", reason: "no activity for \($idle / 86400 | floor) days"}
      else {me: $me, mine: ($login == $me), requested: (.roles | any(. == "reviewer")), checks: $checks,
        label: $label, decision: $n.reviewDecision, push: $push, draft: $n.isDraft, rounds: $records,
        approvers: ([$reviews[] | select(.state == "APPROVED") | .user.login // empty] | unique),
        my: ([$reviews[] | select((.user.login // "") == $me)] | sort_by(.submitted_at // "") | last),
        opinion: ([$reviews[] | select((.user.login // "") == $me and
            (.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED"))]
          | sort_by(.submitted_at // "") | last | if .state? == "DISMISSED" then null else . end),
        activity: ([(($reviews[], $comments[]) | select(.user | status_other($me))
            | {at: (.submitted_at // .created_at),
              what: (.user.login + if .submitted_at then " reviewed" else " commented" end)}),
          ($records[] | {at: .posted_at, what: "round \(.round)"})]
          | map(select((.at // "") > $push)) | sort_by(.at) | last),
        waiting: [$n.reviewRequests.nodes[]?.requestedReviewer | .login // .slug // empty | select(. != $me)]}
        | status_turn end),
    label: (if $hide == "stale" then "stale" else $label end),
    flags: $loop.flags,
    rounds: ($records | map(status_round)),
    threads: ([$n.reviewThreads.nodes[]?] | {open: map(select((.isResolved or .isOutdated) | not)) | length,
      outdated_unresolved: map(select(.isOutdated and (.isResolved | not))) | length,
      resolved: map(select(.isResolved)) | length}),
    restart_of: null, superseded_by: null, worktree: .worktree, shepherd_pending: 0,
    loop_check: (if $records == [] then null else $loop end)}};

# One account's part: {account, keyhost, open, prs}. $prs: status_pr's input per PR, $roles: [{id, role}]. Each PR is
# status_pr's {hide, pr}; open is the folder of each open PR read, hidden or not, as gc names it (host/owner/repo/N in
# lowercase).
def status_account($prs; $roles; $host; $keyhost; $me; $failure; $stale_days):
  now as $time
  | (reduce $roles[] as $r ({}; .[$r.id] += [$r.role])) as $rolemap
  | {account: {host: $host, user: (if $me == "" then null else $me end), ok: ($failure == ""),
      error: (if $failure == "" then null else $failure end)},
    keyhost: $keyhost,
    open: [$prs[].node | "\($keyhost)/\(.repository.nameWithOwner)/\(.number)" | ascii_downcase],
    prs: [$prs[] | ($rolemap[.node.id] // []) as $r
      | .roles = (["author", "reviewer", "reviewed"] | map(select(. as $x | $r | any(. == $x))))
      | status_pr($keyhost; $me; $time; $stale_days * 86400)]};

# True when the config's ignore list $patterns names the PR whose key is the input (host/owner/repo#N): owner/repo,
# owner/* or owner/repo#N, each with an optional host/ before it (without one, any host), in lowercase, a host without
# https's default port.
def status_ignored($patterns):
  (ascii_downcase | capture("^(?<h>[^/]+)/(?<o>[^/]+)/(?<r>[^/#]+)#(?<n>[0-9]+)$")) as $k
  | any($patterns[] | ascii_downcase | split("/") | if length == 2 then [null] + . else . end | select(length == 3);
    (.[0] == null or (.[0] | sub(":443$"; "")) == $k.h) and .[1] == $k.o
    and (.[2] == "*" or .[2] == $k.r or .[2] == "\($k.r)#\($k.n)"));

def status_rank: {churning: 0, "nit-loop": 1, converging: 2, early: 3, ready: 4}[. // ""] // 5;

# The number of the PR whose key is the input.
def status_number: sub(".*#"; "") | tonumber;

# True when the description $body says it replaces the PR $a: "replaces", "supersedes", "restarts" or "restart of", in
# any case, a word on its own, with an optional colon, then #N or the PR's URL (any scheme and case, and what follows
# its number, such as /files, does not matter).
def status_says_replaces($body; $a):
  ($a.url | ascii_downcase | sub("^https?://"; "")) as $url
  | ($a.key | status_number) as $n
  | ("(?i)\\b(?:replaces|supersedes|restarts|restart\\s+of):?\\s+"
    + "(#[0-9]+|https?://[^\\s/]+/[^\\s/]+/[^\\s/]+/pull/[0-9]+)") as $re
  | any($body // "" | scan($re) | .[0] | ascii_downcase;
    if startswith("#") then .[1:] | tonumber == $n else sub("^https?://"; "") == $url end);

# True when the PR $b supersedes $a (each status_pr's {body, pr}): a newer PR (created later) by the same author, in the
# same repo, with the same title (trimmed, in any case) or a description that says it replaces $a.
def status_supersedes($a; $b):
  ($a.pr.key | ascii_downcase | sub("#[0-9]+$"; "")) == ($b.pr.key | ascii_downcase | sub("#[0-9]+$"; ""))
  and ($a.pr.author | ascii_downcase) == ($b.pr.author | ascii_downcase) and $a.pr.author != "ghost"
  and ($b.pr.created_at // "") > ($a.pr.created_at // "")
  and (([$a, $b] | map(.pr.title // "" | ascii_downcase | gsub("^\\s+|\\s+$"; "")) | .[0] == .[1])
    or status_says_replaces($b.body; $a.pr));

# The key of the newest of status_pr's {body, pr}, by creation then number, or null.
def status_newest: max_by([.pr.created_at // "", (.pr.key | status_number)]) | .pr.key;

# Each of status_pr's {body, pr} with superseded_by (the newest PR that supersedes it) and restart_of (the most recent
# PR it supersedes).
def status_relate:
  . as $all
  | map(. as $x
    | .pr.superseded_by = ([$all[] | select(status_supersedes($x; .))] | status_newest)
    | .pr.restart_of = ([$all[] | select(status_supersedes(.; $x))] | status_newest));

# The whole status from the accounts' parts, in the accounts' order. $opts: {all, ignore (the config's list), role
# ("author": --mine, "reviewer": --reviewing, or null)}. The role is an account's: an account's row of a PR is kept only
# when that account's own roles match. A PR that more than one account read is listed once: its kept row whose turn is
# the most yours (me, then merge, then author, then others), the first account's of those, with the roles of all its
# kept rows. Bots, stale PRs and those the ignore list names are counted, and listed only with all (then none is
# counted, and an ignored one is flagged ignored). Superseded and restarts are told among all of them, hidden or not
# (status_relate). My turn first, then Churning, Nit loop, Converging, Early, Ready and the rest (a superseded PR with
# the rest, whatever its turn and label), then the most recently updated first.
def status_merge($gc; $opts):
  . as $parts
  | [to_entries[] | .key as $i | .value.prs[] | .i = $i
    | select($opts.role == null or any(.pr.roles[]; . == $opts.role or ($opts.role == "reviewer" and . == "reviewed")))]
  | [group_by(.pr.key | ascii_downcase)[]
    | . as $g
    | sort_by([({me: 0, merge: 1, author: 2}[.pr.turn.who] // 3), .i]) | .[0] | del(.i)
    | .pr.roles = (["author", "reviewer", "reviewed"] | map(select(. as $x | any($g[].pr.roles[]; . == $x))))
    | if .pr.key | status_ignored($opts.ignore) then .hide = "ignored" | .pr.flags += ["ignored"] else . end]
  | status_relate as $each
  | {schema: 1, generated_at: (now | todate), accounts: ($parts | map(.account)),
    hidden: ([$each[] | select(.hide != null and ($opts.all | not)) | .hide] as $h
      | {bots: ($h | map(select(. == "bots")) | length), stale: ($h | map(select(. == "stale")) | length),
        ignored: ($h | map(select(. == "ignored")) | length)}),
    gc_candidates: $gc,
    prs: ([$each[] | select($opts.all or .hide == null) | .pr]
      | sort_by([(if .turn.who == "me" and .superseded_by == null then 0 else 1 end),
        (if .superseded_by == null then .label | status_rank else 5 end),
        -((.updated_at // "") | try fromdateiso8601 catch 0)]))};

def status_age($time):
  ($time - (try fromdateiso8601 catch $time)) as $s
  | if $s < 60 then "now" elif $s < 3600 then "\($s / 60 | floor)m" elif $s < 86400 then "\($s / 3600 | floor)h"
  elif $s < 1209600 then "\($s / 86400 | floor)d" else "\($s / 604800 | floor)w" end;

def status_label_name:
  if . == "in-review" then "In review" elif . == "nit-loop" then "Nit loop" else (.[:1] | ascii_upcase) + .[1:] end;

# The table's column names.
def status_header: ["TURN", "PR", "LABEL", "ROUNDS", "BLOCKING", "APPROACH", "SIZE", "AGE", "TITLE"];

# A PR's cells in the table: its key without the host when that is github.com, the blocking count of its last four
# rounds, and its whole title.
def status_cells($time):
  def dash: if . == null or . == "" then "–" else tostring end;
  [.turn.who, (.key | sub("^github\\.com/"; "")), (.label | status_label_name), (.rounds | length | tostring),
    ([.rounds[] | if .code_review == false then "–" else .blocking // "?" | tostring end]
      | if length > 4 then "…" + (.[-4:] | join(" ")) else join(" ") | dash end),
    (.rounds | last | .approach | dash),
    ((.size.additions + .size.deletions) | if . >= 1000 then "\(. / 100 | floor / 10)k" else tostring end)
      + " \(.size.files)f",
    (.created_at | status_age($time)), .title];

# A PR's notes on its ↳ line: its flags, the PR it restarts (with that PR's rounds and label, or "hidden" when $prs, the
# PRs listed, lacks it), and the PR that supersedes it.
def status_notes($prs):
  .flags + [(.restart_of | strings | . as $k | "restart of #\(status_number) "
      + ([$prs[] | select(.key == $k)][0]
        | if . == null then "(hidden)"
        else "(\(status_plural(.rounds | length; "round")), \(.label | status_label_name))" end)),
    (.superseded_by | strings | "superseded by #\(status_number)")];

# The lines after the table: that there are no PRs, and after an empty line the hidden PRs and the review worktrees of
# merged or closed PRs, which gc looks at.
def status_footer:
  (select(.prs == []) | "No open PRs to show."),
  ([(.hidden | (.bots + .stale + .ignored) as $n | select($n > 0)
    | "\($n) hidden: " + ([(select(.bots > 0) | "\(.bots) bots"), (select(.stale > 0) | "\(.stale) stale"),
      (select(.ignored > 0) | "\(.ignored) ignored")] | join(" · ")) + "  (--all shows them)"),
    (.gc_candidates | numbers | select(. > 0) | status_plural(.; "review worktree")
      + " of merged or closed PRs: gh pr-review gc --dry-run says which it removes")]
  | select(length > 0) | "\n" + join(" · "));

# The table for a person: one row per PR (status_cells, a title cut at 60 characters), its notes on a ↳ line below it,
# then status_footer.
def status_table:
  def pad($w): if $w > length then . + ([range($w - length) | " "] | add) else . end;
  now as $time
  | . as $s
  | ([status_header]
    + [$s.prs[] | status_cells($time) | .[-1] |= if length > 60 then .[:59] + "…" else . end]) as $rows
  | ($rows | transpose | map(map(length) | max)) as $w
  | (range(0; $rows | length) as $i
    | ($rows[$i] | [range(0; length) as $c | .[$c] | pad($w[$c])] | join("  ") | sub(" +$"; "")),
    (select($i > 0) | $s.prs[$i - 1] | status_notes($s.prs) | select(length > 0)
      | ("" | pad($w[0] + 2)) + "↳ " + join(" · "))),
  ($s | status_footer);

# The table in Markdown, for a note or a chat message: the same rows (whole titles), each key a link to its PR, the
# notes in the title's cell after a <br>, then status_footer. A cell escapes \, |, ` and < with a backslash, so a title
# shows as it is and can't break the table.
def status_md:
  def esc: gsub("(?<c>[\\\\|`<])"; "\\\(.c)");
  def row: "| " + join(" | ") + " |";
  now as $time
  | . as $s
  | (select($s.prs != []) | (status_header | row), (status_header | map("---") | row),
    ($s.prs[] | . as $p | status_cells($time) | map(esc) | .[1] = "[\(.[1])](\($p.url))"
      | .[-1] += ($p | status_notes($s.prs) | if length > 0 then "<br>↳ " + join(" · ") else "" end) | row)),
  ($s | status_footer);
