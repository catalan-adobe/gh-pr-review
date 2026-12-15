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

# A PR node's key in status_local_rounds' object: "<owner>/<repo>/<N>", in lowercase, from the repository the PR's key
# names (status_pr).
def status_local_key: "\(.repository.nameWithOwner)/\(.number)" | ascii_downcase;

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
# The replies in the PR's review threads that status reads (the last 10 of each of the first 100 threads), as comments:
# what lifts a loop-check stop with the reviews and comments, as the rounds check counts the PR's inline comments.
def status_thread_comments:
  [.node.reviewThreads.nodes[]?.latest.nodes[]?
    | {created_at: .createdAt, body: (.body // ""), user: (.author | status_user)}];
def status_author: .node.author | status_user | .login // "ghost";
def status_size: {lines: (.additions + .deletions), files: .changedFiles};

def status_plural($n; $word): "\($n) \($word)\(if $n == 1 then "" else "s" end)";

# Whose turn it is, {who, reason}, from the facts status_pr gathers. My turn adds an opaque event key that the dashboard
# can compare without treating unrelated updatedAt changes as new activity. The first rule wins: my PR's failing
# checks; Ready and approved; my requested review not given since the last push; a review or comment by someone else
# on my PR since my last push; my review since the last push, when my change request stands or my round since the push
# left open blockers (unless that round is Ready: an approval whose open findings are follow-ups). "My review" is my latest one, whatever its state; my change request stands while it is my latest
# approval or change request (a comment after it leaves it, a dismissal clears it), as GitHub counts it. A gh-pr-review
# round is a review, whoever posted it. The last push is the last commit's date.
def status_turn:
  . as $f
  | ($f.rounds | map(select((.reviewer // "") == $f.me)) | last) as $myround
  | (($f.my.submitted_at // "") > $f.push) as $reviewed
  | if $f.mine and ($f.checks == "failure" or $f.checks == "error") then
    {who: "me", reason: "checks fail", event: (["checks", $f.head] | tojson)}
  elif $f.label == "ready" and $f.decision == "APPROVED" then
    {who: "merge", reason: ((if $f.approvers == [] then "approved" else "approved by \($f.approvers | join(", "))" end)
      + (if $f.checks == "success" then " · checks green" else "" end))}
  elif $f.requested and ($reviewed | not) then
    {who: "me", reason: (if $f.my == null then "review requested" else "review requested again after a push" end),
      event: (["request", $f.head] | tojson)}
  elif $f.mine and $f.activity != null then
    {who: "me", reason: "\($f.activity.what) after your last push", event: (["activity", $f.activity] | tojson)}
  elif $reviewed and $f.opinion.state == "CHANGES_REQUESTED" then
    {who: "author", reason: ("you asked for changes"
      + (if $myround != null and $myround.review_id == $f.opinion.id then " in round \($myround.round)" else "" end))}
  elif $reviewed and $myround != null and ($myround.posted_at // "") > $f.push
    and ($myround.counts.open_blocking // 0) > 0
    # My round is Ready, an approval: its open findings are follow-ups, not the author's turn, whatever came after it.
    and (([range(0; $f.rounds | length) | select($f.rounds[.] == $myround)] | last) as $i
      | ($i != null and $f.round_labels[$i] == "ready") | not) then
    {who: "author",
      reason: "you left \(status_plural($myround.counts.open_blocking; "open finding")) in round \($myround.round)"}
  elif $f.waiting != [] then {who: "others", reason: "waiting on a review from \($f.waiting | join(", "))"}
  elif $f.draft then {who: "others", reason: "draft"}
  else {who: "others", reason: "waiting on others"}
  end;

# The latest comment's time of each of the PR's review threads (GraphQL nodes) that waits on $me: neither resolved nor
# outdated, its last comment by a person other than $me (status_other), and on my PR ($mine) or started by $me. A
# thread without its comments' authors (a cache of older code) waits on no one.
def status_waiting_threads($me; $mine):
  [.[] | select((.isResolved or .isOutdated) | not)
    | (.latest.nodes[-1]? // null) as $last
    | select($last != null and ($last.author | status_user | status_other($me)))
    | select($mine or ((.started.nodes[0]?.author | status_user | .login // "") == $me))
    | $last.createdAt // ""];

# Each person's standing opinion, from reviews in REST shape: their latest approval or change request, none when a
# dismissal is latest, as GitHub counts it.
def status_opinions:
  [group_by(.user.login // "")[]
    | map(select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED"))
    | sort_by(.submitted_at // "") | last | select(. != null and .state != "DISMISSED")];

def status_step($stage; $action; $text; $since):
  {stage: $stage, action: $action, text: $text, since: ($since | if . == "" then null else . end)};

# The PR's next action, {stage, action, text, since}: the stage is "now" (my move), "hand" (my move: a hand-off, as
# asking for a review) or "wait" (someone else's move). The first rule that holds, from the facts status_pr gathers
# (status_turn's and a few more): on my PR, failing checks; approved (merge, or wait for running checks; a draft is
# marked ready first); a review or comment by a person after my last push; review threads waiting on me; a person's
# change request that stands while they are not requested again; the last round reviewed the head and left open
# blockers and is not Ready (or skipped the code review: the approach needs a rethink); a head the last round did not
# review, the label not Ready: the next round, or the loop check's suggestion when it stops it; reviewers requested; a
# draft; else find a reviewer. When a stop may be lifted by threads or replies status did not read (threads_cut), the
# round, with a word that the loop check may stop it. My own rounds are not activity: their findings count through the
# round rules. A round reviewed the head when its head_sha is the PR's head (a round posts after a push that came while
# it ran, and still reviewed the commit before it); without either, when it was posted after the last push. On
# another's PR: my review requested and not given since the push (a review of mine on the head commit is one), or
# requested again since my last review of the head; my change request standing, or my round's open blockers, and a push
# since (since the push when the obligation stood then, else since the round); any other review of mine (a comment, an
# approval, a Ready round) and a push since (since the push);
# review threads waiting on me; then waiting on the author (my change request or my round's blockers), the author's
# merge (approved), the reviewers requested, or others. since: when the PR entered the stage, as the data tells it (the
# push, the round, the review, the request), or null; status_pr keeps it from before the PR's creation.
def status_next:
  . as $f
  | def label_of($r): ([range(0; $f.rounds | length) | select($f.rounds[.] == $r)] | last) as $i
      | if $i == null then null else $f.round_labels[$i] end;
  def covers($r):
    if ($r.head_sha | type) == "string" and ($f.head_oid | type) == "string" then $r.head_sha == $f.head_oid
    else ($r.posted_at // "") > $f.push end;
  ($f.rounds | last) as $round
  | ($f.label == "ready") as $ready
  | ([($f.reviews[], $f.comments[]) | select(.user | status_other($f.me))
      | {at: (.submitted_at // .created_at // ""), login: .user.login} | select(.at > $f.push)]
    | sort_by(.at)) as $after
  | ($f.reviews | status_opinions | map(select(.user | status_other($f.me)))) as $opinions
  | [$opinions[] | select(.state == "CHANGES_REQUESTED") | .user.login
      | select(. as $l | any($f.people_waiting[]; . == $l) | not)] as $ask
  | ($f.people_waiting | map($f.requests[.] // empty) | min) as $asked
  | ([$f.reviews[] | select(.state == "APPROVED") | .submitted_at // ""] | max) as $approved
  | if $f.mine then
    if $f.checks == "failure" or $f.checks == "error" then status_step("now"; "fix-checks"; "Fix the checks"; $f.push)
    elif $f.decision == "APPROVED" and $f.draft then
      status_step("hand"; "mark-ready"; "Mark ready for review"; $approved)
    elif $f.decision == "APPROVED" then
      if $f.checks == "pending" or $f.checks == "expected" then
        status_step("wait"; "checks"; "Checks running"; $approved)
      else status_step("now"; "merge"; "Merge"; $approved) end
    elif $after != [] then status_step("now"; "answer"; "Answer \($after | map(.login) | unique | join(", "))";
      $after[-1].at)
    elif $f.threads != [] then
      status_step("now"; "threads"; "Answer \(status_plural($f.threads | length; "thread"))"; $f.threads | max)
    elif $ask != [] then status_step("hand"; "ask-again"; "Ask \($ask | join(", ")) to review again"; $f.push)
    elif $round != null and covers($round) and $round.code_review == false then
      status_step("now"; "rethink"; "Rethink the approach (round \($round.round))"; $round.posted_at)
    elif $round != null and covers($round) and ($ready | not) and ($round.counts.open_blocking // 1) > 0 then
      status_step("now"; "fix-findings"; (if $round.counts.open_blocking == null then "Read round \($round.round)"
        else "Fix \(status_plural($round.counts.open_blocking; "finding")) (round \($round.round))" end);
        $round.posted_at)
    elif $round != null and (covers($round) | not) and ($ready | not) then
      ([$f.push, $round.posted_at // ""] | max) as $since
      | if $f.loop.decision == "stop" and $f.threads_cut then
        status_step("now"; "round"; "Run round \($round.round + 1) (the loop check may stop it: --check says)"; $since)
      elif $f.loop.decision == "stop" then
        status_step("now"; "loop-stop"; $f.loop.suggestion // "The loop check stops round \($round.round + 1)"; $since)
      else status_step("now"; "round"; "Run round \($round.round + 1)"; $since) end
    elif $f.people_waiting != [] then
      status_step("wait"; "review"; "Waiting on \($f.people_waiting | join(", "))"; $asked // $f.push)
    elif $f.draft and $ready then
      status_step("hand"; "mark-ready"; "Mark ready for review"; $round.posted_at // $f.push)
    elif $f.draft then status_step("now"; "draft"; "Finish the draft"; $f.push)
    else status_step("hand"; "find-reviewer"; "Find a reviewer"; [$round.posted_at // "", $f.push] | max) end
  else
    ($f.rounds | map(select((.reviewer // "") == $f.me))) as $myrounds
    | ($myrounds | last) as $myround
    | def blocks($r): $r != null and ($r.counts.open_blocking // 0) > 0 and label_of($r) != "ready";
    # A review of mine reviewed the head when it is on the head commit (both known); without them, when my round posted
    # it, when the round covers the head, whenever it posted (a push while it ran); else when it came after the push.
    # $covered: the last.
    def on_head($r): if ($r.commit_id | type) == "string" and ($f.head_oid | type) == "string" then
        $r.commit_id == $f.head_oid
      else ($myrounds | map(select(.review_id == $r.id)) | last) as $mr
        | if $mr != null then covers($mr) else ($r.submitted_at // "") > $f.push end end;
    ([$f.reviews[] | select((.user.login // "") == $f.me) | select(on_head(.)) | .submitted_at // ""] | max) as $covered
    | ($covered != null) as $reviewed
    | blocks($myround) as $blocked
    # Requested again since the last review of mine that reviewed the head (a round on an older commit is no answer).
    | (($f.requests[$f.me] // "") > ($covered // $f.my.submitted_at // "")) as $asked_again
    | if $f.requested and (($reviewed | not) or $asked_again) then
      status_step("now"; "review"; (if $f.my == null then "Review" else "Review again" end);
        $f.requests[$f.me] // $f.push)
    elif ($reviewed | not) and ($f.opinion.state == "CHANGES_REQUESTED" or $blocked) then
      # Since the push when it already asked for another review then (my change request standing at the push, or my
      # last round before it left blockers); else since my round that left the blockers, posted later (it ran while
      # the push came), or my change request, made after it on an older commit: the first of them, from the push.
      (([$f.reviews[] | select((.user.login // "") == $f.me and (.submitted_at // "") <= $f.push
          and (.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED"))]
        | sort_by(.submitted_at // "") | last | .state?) == "CHANGES_REQUESTED"
        or blocks($myrounds | map(select((.posted_at // "") <= $f.push)) | last)) as $due
      | status_step("now"; "review-again"; "Review again";
        if $due then $f.push else [(if $blocked then $myround.posted_at // empty else empty end),
          (if $f.opinion.state == "CHANGES_REQUESTED" then $f.opinion.submitted_at // empty else empty end)
          | [., $f.push] | max] | min // $f.push end)
    # Any other review of mine (a comment, an approval, a Ready round, a reply in a thread) is due again once the head
    # moves on from it: the author's push asks for a look at what changed, whether or not they ask for it again.
    elif ($reviewed | not) and $f.my != null then status_step("now"; "review-again"; "Review again"; $f.push)
    elif $f.threads != [] then
      status_step("now"; "threads"; "Answer \(status_plural($f.threads | length; "thread"))"; $f.threads | max)
    elif $f.opinion.state == "CHANGES_REQUESTED" then
      status_step("wait"; "author"; "On \($f.author): you asked for changes"; $f.opinion.submitted_at)
    elif $blocked and covers($myround) then
      status_step("wait"; "author"; "On \($f.author): \(status_plural($myround.counts.open_blocking; "open finding"))"
        + " (round \($myround.round))"; $myround.posted_at)
    elif $f.decision == "APPROVED" then status_step("wait"; "author-merge"; "\($f.author) to merge"; $approved)
    elif $f.people_waiting != [] then
      status_step("wait"; "review"; "Waiting on \($f.people_waiting | join(", "))"; $asked // $f.push)
    else status_step("wait"; "others"; "Waiting on others"; null) end
  end;

# Why a PR is hidden: "bots" (its author, {login, type}, is a bot), "stale" (no update for $stale seconds: $idle), or
# null.
def status_hide($author; $idle; $stale):
  if $author | status_bot then "bots" elif $idle > $stale then "stale" else null end;

# A PR's label but Stale, from its round records, their loop check ($loop), its reviews (REST shape, not pending) and
# its author's login: its loop label when it has rounds (In review when none of them reviewed code), else In review once
# a person other than its author reviewed it, else New.
def status_round_label($records; $loop; $reviews; $login):
  if $records != [] then $loop.label // "in-review"
  elif any($reviews[]; .user | status_other($login)) then "in-review"
  else "new" end;

# A PR's label, as status shows it: stale when status_hide says so, else status_round_label. The shepherd's change key
# reads it so too (shepherd_key_now in lib/shepherd.sh).
def status_label($records; $loop; $reviews; $author; $idle; $stale):
  if status_hide($author; $idle; $stale) == "stale" then "stale"
  else status_round_label($records; $loop; $reviews; $author.login // "ghost") end;

# One PR of status --json, and why it is hidden ("bots", "stale" or null): {hide, pr}. In: {node (the GraphQL PR),
# roles, reviews (status_review's shape), records (round_records), loop (loop_decide), worktree}. The key is show's:
# $keyhost (host_key of the host), GitHub's owner/repo, and the number. $time and $stale in seconds.
def status_pr($keyhost; $me; $time; $stale; $held):
  .node as $n | .records as $records | .loop as $loop
  | ($n.author | status_user) as $author
  | status_author as $login
  | ($n.commits.nodes[0].commit // {}) as $commit
  | ($commit.statusCheckRollup.state | if type == "string" then ascii_downcase else null end) as $checks
  | status_reviews as $reviews
  | status_comments as $comments
  | ($time - ($n.updatedAt | fromdateiso8601)) as $idle
  # A PR on hold (its key in $held, in lowercase: status_org's) is never stale: it stays listed while it waits.
  | (status_hide($author; $idle; $stale)
    | if . == "stale" and $held["\($keyhost)/\($n.repository.nameWithOwner)#\($n.number)" | ascii_downcase] != null
      then null else . end) as $hide
  | status_round_label($records; $loop; $reviews; $login) as $label
  | ($commit.committedDate // "") as $push
  | ({me: $me, mine: ($login == $me), requested: (.roles | any(. == "reviewer")), checks: $checks,
      label: $label, decision: $n.reviewDecision, head: ($n.headRefOid // $push), push: $push, draft: $n.isDraft,
      rounds: $records, round_labels: ($loop.labels // []),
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
      waiting: [$n.reviewRequests.nodes[]?.requestedReviewer | .login // .slug // empty | select(. != $me)],
      # What status_next reads besides: the reviewers requested who are people (or teams), the last time each was
      # requested, the review threads that wait on me, the reviews and comments, and the author.
      people_waiting: [$n.reviewRequests.nodes[]?.requestedReviewer | select(.__typename? != "Bot")
        | .login // .slug // empty | select(. != $me)],
      requests: (reduce ($n.timelineItems.nodes[]? | select(.requestedReviewer != null)
        | {name: (.requestedReviewer | .login // .slug // ""), at: (.createdAt // "")} | select(.name != ""))
        as $e ({}; if (.[$e.name] // "") < $e.at then .[$e.name] = $e.at else . end)),
      threads: ([$n.reviewThreads.nodes[]?] | status_waiting_threads($me; $login == $me)),
      reviews: $reviews, comments: $comments, author: $login, head_oid: $n.headRefOid, loop: $loop,
      # Threads status did not read (past the first 100), or a thread whose replies it read only in part (its last 10),
      # the first of them after the last round: those replies may lift a loop-check stop, which status can't tell.
      threads_cut: ($n.reviewThreads.pageInfo.hasNextPage == true
        or any($n.reviewThreads.nodes[]?.latest; .pageInfo.hasPreviousPage == true
          and (.nodes[0].createdAt // "") > ($records[-1].posted_at // "")))}) as $facts
  | {hide: $hide, body: ($n.body // ""), pr: {
    key: "\($keyhost)/\($n.repository.nameWithOwner)#\($n.number)", url: $n.url, title: $n.title, author: $login,
    account: $me, head: ($n.headRefOid // null),
    roles: .roles, draft: $n.isDraft, checks: $checks,
    size: {additions: $n.additions, deletions: $n.deletions, files: $n.changedFiles},
    created_at: $n.createdAt, updated_at: $n.updatedAt,
    turn: (if $hide == "stale" then {who: "others", reason: "no activity for \($idle / 86400 | floor) days"}
      else $facts | status_turn end),
    next: ($facts | status_next | .since |= if . != null and . < ($n.createdAt // "") then $n.createdAt else . end),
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
def status_account($prs; $roles; $host; $keyhost; $me; $failure; $stale_days; $held):
  now as $time
  | (reduce $roles[] as $r ({}; .[$r.id] += [$r.role])) as $rolemap
  | {account: {host: $host, user: (if $me == "" then null else $me end), ok: ($failure == ""),
      error: (if $failure == "" then null else $failure end)},
    keyhost: $keyhost,
    open: [$prs[].node | "\($keyhost)/\(.repository.nameWithOwner)/\(.number)" | ascii_downcase],
    prs: [$prs[] | ($rolemap[.node.id] // []) as $r
      | .roles = (["author", "reviewer", "reviewed"] | map(select(. as $x | $r | any(. == $x))))
      | status_pr($keyhost; $me; $time; $stale_days * 86400; $held)]};

# The config's holds and lanes ({hold, lanes}, organize_config's, lib/organize.sh) as status reads them: held, each
# held PR's key in lowercase → {note, since, lane} (lane: null when the PR itself is held, the lane's name when it is
# held because its lane is; a PR held both ways shows its own hold); lane_of, each PR's key in lowercase → its lane (the
# first lane that lists it); lanes, [{name, hold}] in the config's order; twice, the keys that more than one lane lists.
def status_org:
  (.hold // []) as $hold | (.lanes // []) as $lanes
  | (reduce $hold[] as $h ({}; ($h.pr | ascii_downcase) as $k
      | if has($k) then . else .[$k] = {note: ($h.note // null), since: ($h.since // null), lane: null} end)) as $own
  # A PR's lane: the first that has it. Only that lane's hold holds it.
  | (reduce ($lanes[] | . as $l | (.prs // [])[] | ascii_downcase | {k: ., l: $l}) as $e ({};
      if has($e.k) then . else .[$e.k] = $e.l end)) as $first
  | {held: (reduce ($first | to_entries[] | select(.value.hold != null)) as $e ($own;
      if has($e.key) then . else .[$e.key] = {note: ($e.value.hold.note // null), since: ($e.value.hold.since // null),
        lane: $e.value.name} end)),
    lane_of: ($first | map_values(.name)),
    lanes: [$lanes[] | {name, hold: (.hold | if . == null then null else {note: (.note // null), since: (.since // null)} end)}],
    twice: ([$lanes[] | (.prs // []) | map(ascii_downcase) | unique[]] | group_by(.) | map(select(length > 1) | .[0]))};

# True when the config's ignore list $patterns names the PR whose key is the input (host/owner/repo#N): owner/repo,
# owner/* or owner/repo#N, each with an optional host/ before it (without one, any host), in lowercase, a host without
# https's default port.
def status_ignored($patterns):
  (ascii_downcase | capture("^(?<h>[^/]+)/(?<o>[^/]+)/(?<r>[^/#]+)#(?<n>[0-9]+)$")) as $k
  | any($patterns[] | ascii_downcase | split("/") | if length == 2 then [null] + . else . end | select(length == 3);
    (.[0] == null or (.[0] | sub(":443$"; "")) == $k.h) and .[1] == $k.o
    and (.[2] == "*" or .[2] == $k.r or .[2] == "\($k.r)#\($k.n)"));

def status_rank: {churning: 0, "nit-loop": 1, converging: 2, early: 3, ready: 4}[. // ""] // 5;

# The order of the next action's stages: my moves first, then my hand-offs, then the others'.
def status_stage_rank: {now: 0, hand: 1, wait: 2}[. // ""] // 3;

# The number of the PR whose key is the input.
def status_number: sub(".*#"; "") | tonumber;

# What the matcher compares of one of status_pr's {body, pr}: its key, its group (its repo and author, in lowercase: a
# PR is compared only with those of its group), number, creation, title (trimmed; lower: in lowercase, its letters A to
# Z; ascii: whether it has only ASCII characters; bucket: its ASCII characters other than letters, which no case folding
# changes, so two titles that differ only in case have the same one), URL (in lowercase, without its scheme) and refs:
# the PRs its description says it replaces, each "#N" or a URL as url has it. A reference is "replaces", "supersedes",
# "restarts" or "restart of", in any case, a word on its own, with an optional colon, then #N or a PR's URL (any scheme
# and case), each a token of its own: #N ends with its number (punctuation may follow it, not a letter, a digit or _:
# #20b2aa is not #20), and so does the URL's number, though a path may follow it, such as /files. The description is
# read in lowercase, its letters A to Z: a regex without (?i) costs a third as much.
def status_facts:
  ("\\b(?:replaces|supersedes|restarts|restart\\s+of):?\\s+"
    + "(#[0-9]+(?!\\w)|https?://[^\\s/]+/[^\\s/]+/[^\\s/]+/pull/[0-9]+(?!\\w))") as $re
  | (.pr.key | rindex("#")) as $hash
  | {key: .pr.key, group: [(.pr.key[:$hash] | ascii_downcase), (.pr.author | ascii_downcase)],
    n: (.pr.key[$hash + 1:] | tonumber), at: (.pr.created_at // ""),
    title: (.pr.title // "" | gsub("^\\s+|\\s+$"; "")),
    url: (.pr.url // "" | ascii_downcase | ltrimstr("https://") | ltrimstr("http://")),
    refs: ([.body // "" | ascii_downcase | scan($re) | .[0]
      | if startswith("#") then "#\(.[1:] | tonumber)" else sub("^https?://"; "") end] | unique)}
  | .lower = (.title | ascii_downcase) | .ascii = (.title | utf8bytelength == length)
  | .bucket = (.title | explode | map(select(. < 65 or (. > 90 and . < 97) or (. > 122 and . < 128))) | implode);

# True when the titles of status_facts' $a and $b are the same in any case: in ASCII lowercase when both are ASCII,
# else as Unicode case folding has it (é and É, ß and SS), with $a's title a regex that matches it only, whole.
def status_same_title($a; $b):
  if $a.ascii and $b.ascii then $a.lower == $b.lower
  else $b.title | test("\\A" + ($a.title | gsub("(?<c>[\\\\.^$|?*+()\\[\\]{}])"; "\\\(.c)")) + "\\z"; "i") end;

# Superseded and restarts among status_pr's {body, pr}, one per PR: {<key in lowercase>: {superseded_by, restart_of}}
# for each PR related to another, a key each. B supersedes A when B is newer (created later), by the same author (in any
# case, never ghost, GitHub's deleted account), in the same repo, and has the same title or a description that says it
# replaces A (status_facts). A's superseded_by is the newest of the PRs that supersede it, B's restart_of the most
# recent of those it supersedes, by creation then number. The PRs are grouped by repo and author, and each group indexes
# its titles (by bucket) and references, so a PR is compared only with the ones whose title may be its own
# (status_same_title) and the ones it names.
def status_relations:
  [map(status_facts | select(.group[1] != "ghost")) | group_by(.group)[] | select(length > 1)
    | (reduce .[] as $f ({}; .[$f.key] = $f)) as $by
    | (reduce .[] as $f ({}; .[$f.bucket] += [$f.key])) as $titles
    | (reduce .[] as $f ({}; .["#\($f.n)"] += [$f.key] | .[$f.url] += [$f.key])) as $refs
    | .[] as $b
    | ([$titles[$b.bucket][] | $by[.] | select(.key != $b.key and .at < $b.at and status_same_title(.; $b))]
      + [$b.refs[] | $refs[.][]? | $by[.] | select(.key != $b.key and .at < $b.at)])
    | unique_by(.key)[] | {a: ., b: $b}] as $pairs
  | ($pairs | group_by(.a.key) | map({key: (.[0].a.key | ascii_downcase),
    value: {superseded_by: (max_by([.b.at, .b.n]) | .b.key)}}) | from_entries)
  * ($pairs | group_by(.b.key) | map({key: (.[0].b.key | ascii_downcase),
    value: {restart_of: (max_by([.a.at, .a.n]) | .a.key)}}) | from_entries);

# The whole status from the accounts' parts, in the accounts' order. $opts: {all, ignore (the config's list), role
# ("author": --mine, "reviewer": --reviewing, or null), org (status_org's: each PR gets its hold and lane, and the
# status the lanes)}. The role is an account's: an account's row of a PR is kept only
# when that account's own roles match. A PR that more than one account read is listed once: its kept row whose turn is
# the most yours (me, then merge, then author, then others), the first account's of those, with the roles of all its
# kept rows. Bots, stale PRs and those the ignore list names are counted, and listed only with all (then none is
# counted, and an ignored one is flagged ignored). Superseded and restarts are told among all the PRs read, hidden or
# not, those the role leaves out too (status_relations), then given to the rows kept. By the next action's stage (now,
# hand, wait), then Churning, Nit loop, Converging, Early, Ready and the rest (a superseded PR after those, whatever its
# next action and label, then a PR on hold), then the most recently updated first.
def status_merge($gc; $opts):
  . as $parts
  | [to_entries[] | .key as $i | .value.prs[] | .i = $i]
  | ([group_by(.pr.key | ascii_downcase)[] | .[0]] | status_relations) as $related
  | [.[] | select($opts.role == null
    or any(.pr.roles[]; . == $opts.role or ($opts.role == "reviewer" and . == "reviewed")))]
  | [group_by(.pr.key | ascii_downcase)[]
    | . as $g
    | sort_by([({me: 0, merge: 1, author: 2}[.pr.turn.who] // 3), .i]) | .[0] | del(.i)
    | .pr.roles = (["author", "reviewer", "reviewed"] | map(select(. as $x | any($g[].pr.roles[]; . == $x))))
    | if .pr.key | status_ignored($opts.ignore) then .hide = "ignored" | .pr.flags += ["ignored"] else . end
    | ($related[.pr.key | ascii_downcase] // {}) as $r
    | .pr.superseded_by = $r.superseded_by | .pr.restart_of = $r.restart_of
    | (.pr.key | ascii_downcase) as $k
    | .pr.hold = ($opts.org.held[$k] // null) | .pr.lane = ($opts.org.lane_of[$k] // null)] as $each
  | {schema: 1, generated_at: (now | todate), accounts: ($parts | map(.account)),
    hidden: ([$each[] | select(.hide != null and ($opts.all | not)) | .hide] as $h
      | {bots: ($h | map(select(. == "bots")) | length), stale: ($h | map(select(. == "stale")) | length),
        ignored: ($h | map(select(. == "ignored")) | length)}),
    gc_candidates: $gc,
    lanes: ($opts.org.lanes // []),
    prs: ([$each[] | select($opts.all or .hide == null) | .pr]
      | sort_by([(if .hold != null then 5 elif .superseded_by == null then .next.stage | status_stage_rank else 3 end),
        (if .superseded_by == null then .label | status_rank else 5 end),
        -((.updated_at // "") | try fromdateiso8601 catch 0)]))};

def status_age($time):
  ($time - (try fromdateiso8601 catch $time)) as $s
  | if $s < 60 then "now" elif $s < 3600 then "\($s / 60 | floor)m" elif $s < 86400 then "\($s / 3600 | floor)h"
  elif $s < 1209600 then "\($s / 86400 | floor)d" else "\($s / 604800 | floor)w" end;

def status_label_name:
  if . == "in-review" then "In review" elif . == "nit-loop" then "Nit loop" else (.[:1] | ascii_upcase) + .[1:] end;

# The table's column names.
def status_header: ["NEXT", "PR", "LABEL", "ROUNDS", "BLOCKING", "APPROACH", "SIZE", "AGE", "TITLE"];

# A PR's cells in the table: its key without the host when that is github.com, the blocking count of its last four
# rounds, and its whole title.
def status_cells($time):
  def dash: if . == null or . == "" then "–" else tostring end;
  [(if .hold != null then "hold" else .next.stage end), (.key | sub("^github\\.com/"; "")), (.label | status_label_name), (.rounds | length | tostring),
    ([.rounds[] | if .code_review == false then "–" else .blocking // "?" | tostring end]
      | if length > 4 then "…" + (.[-4:] | join(" ")) else join(" ") | dash end),
    (.rounds | last | .approach | dash),
    ((.size.additions + .size.deletions) | if . >= 1000 then "\(. / 100 | floor / 10)k" else tostring end)
      + " \(.size.files)f",
    (.created_at | status_age($time)), .title];

# A PR's notes on its ↳ line: its next action's text, its hold (with its lane's, and its note) and its lane, its
# flags, the PR it restarts (with that PR's rounds and label, or "hidden" when $prs, the PRs listed, lacks it), and the
# PR that supersedes it.
def status_notes($prs):
  [.next.text | strings]
  + [.hold | objects | "on hold\(if .lane then " with its lane" else "" end)\(if .note then ": \(.note)" else "" end)"]
  + [.lane | strings | "lane \(.)"] + .flags + [(.restart_of | strings | . as $k | "restart of #\(status_number) "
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

# The table for a person: one row per PR (status_cells, a title cut at 60 characters), its notes on a ↳ line below it
# (a note's line breaks as spaces),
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
      | ("" | pad($w[0] + 2)) + "↳ " + (join(" · ") | gsub("\\s*[\r\n]+\\s*"; " ")))),
  ($s | status_footer);

# The table in Markdown, for a note or a chat message: the same rows (whole titles), each key a link to its PR, the
# notes in the title's cell after a <br>, then status_footer. A cell's text escapes with a backslash each character
# Markdown reads inline (\ ` * _ [ ] < > ! | ~ &, and a # at its start: GitHub and Obsidian drop the backslash before
# any ASCII punctuation), so a title shows as it is (*literal* is not emphasis, [x](y) not a link) and can't break the
# table. The notes escape too (a next action names logins and teams), a note's line breaks as <br>; the key's link and
# the <br>↳ before the notes are the renderer's own.
def status_md:
  def esc: gsub("(?<c>[\\\\`*_\\[\\]<>!|~&])"; "\\\(.c)") | if startswith("#") then "\\" + . else . end;
  def row: "| " + join(" | ") + " |";
  now as $time
  | . as $s
  | (select($s.prs != []) | (status_header | row), (status_header | map("---") | row),
    ($s.prs[] | . as $p | status_cells($time) | map(esc) | .[1] = "[\(.[1])](\($p.url))"
      | .[-1] += ($p | status_notes($s.prs)
        | if length > 0 then "<br>↳ " + (join(" · ") | esc | gsub("\r\n|[\r\n]"; "<br>")) else "" end) | row)),
  ($s | status_footer);
