# The shepherd's rules: its action catalog, the check of a model's proposal, the PRs it looks at, and the change key
# that tells whether a PR moved since its last proposal. Load with: jq -L "$LIB_DIR" 'include "shepherd"; …'

# The actions the shepherd may propose: what each is for, what it must not do, and the fields its proposal needs. One
# entry here, one executor function (shepherd_apply_<action> in lib/shepherd.sh, dots and dashes as _) and its steps in
# shepherd_preview (lib/shepherd.sh: what approving it posts) add an action. risk: what inbox --json says of it (the
# dashboard's default button). needs: "body" (the Markdown posted on the PR), "issue" ({title, body}: the issue opened in the PR's repo);
# optional: "reviewers" (logins re-requested, only those already on the PR). none is never posted.
def shepherd_catalog: {
  "comment.loop-check": {
    risk: "low", needs: ["body"], optional: [],
    purpose: "Comment on the PR with the round trend (the blocking counts per round), what is settled, and the one question to answer before another round.",
    constraints: ["Only when the loop does not converge (Churning, Nit loop, or a loop check that stops the next round).",
      "Quote the numbers from the round records; never invent findings.",
      "One question, addressed to whoever can answer it."]},
  "comment.nudge": {
    risk: "low", needs: ["body"], optional: ["reviewers"],
    purpose: "Remind whoever's turn it is, in one short comment; may re-request a review from reviewers already on the PR.",
    constraints: ["Short and polite: say what is waiting and on whom.",
      "reviewers: only logins listed as involved in the input (they reviewed the PR or are requested on it); never the PR's author.",
      "Not when the turn is the person running the shepherd: then propose none."]},
  "issue.follow-ups": {
    risk: "low", needs: ["issue"], optional: [],
    purpose: "Open one checklist issue in the PR's repo with the Later items and the open non-blocking findings; the tool then links it from a PR comment it writes itself.",
    constraints: ["issue.title: short, and names the PR (#N).",
      "issue.body: a Markdown checklist, one `- [ ]` item per finding, starting with its ID in bold as the round records give it (`- [ ] **L3** · a.sh:12 — title`), then its file:line and title, from the round records only. The ID keeps an item from being filed twice in the PR's follow-up issue.",
      "Only when the remaining findings can wait: a Nit loop, or a Ready PR with Later items.",
      "Not when a round record names the PR's follow-up issue (follow_up.number): the rounds file their Later items there, and approving would post nothing."]},
  "none": {
    risk: "none", needs: [], optional: [],
    purpose: "Nothing to do now. Say why in reason.",
    constraints: ["Use it whenever no other action clearly helps."]}
};

# The longest text the shepherd posts: GitHub takes 65,536 characters, the marker and the footer need some.
def shepherd_max_body: 60000;

# A string without leading or trailing whitespace (jq 1.6 has no trim).
def shepherd_trim: sub("^\\s+"; "") | sub("\\s+$"; "");

# A bot's login.
def shepherd_bot: test("\\[bot\\]$");

# What a PR is now, from `gh pr view --json state,headRefOid,author,reviews,reviewRequests` (the input), each review
# with generated: whether it is a gh-pr-review round's (is_generated_review in lib/records.jq, which
# shepherd_facts_json adds): {state, head, last_human_review (the time of the latest review by a person that is not
# generated nor pending, or null), involved (the logins a nudge may re-request: those who reviewed or are requested,
# but the author, bots and $me)}. The number of rounds is not here: the trusted rounds' (shepherd_key_now in
# lib/shepherd.sh).
def shepherd_facts($me):
  (.author.login // "") as $author
  | {state: .state, head: .headRefOid,
    last_human_review: ([.reviews[]? | select((.generated | not) and .state != "PENDING"
        and ((.author.login // "") | . != "" and (shepherd_bot | not)))
      | .submittedAt // empty] | sort | last),
    involved: ([(.reviews[]?.author.login // empty), (.reviewRequests[]? | .login // empty)]
      | map(select(. != $author and . != $me and (shepherd_bot | not))) | unique)};

# The change key of shepherd_facts' output (the input): what must move for the shepherd to look at a PR again.
# $rounds: the number of its trusted rounds; $label: its status label (status_label in lib/status.jq).
def shepherd_key($rounds; $label): {head, rounds: $rounds, last_human_review, label: $label};

# The fields of a change key.
def shepherd_key_fields: ["head", "rounds", "last_human_review", "label"];

# True when two keys match, in all four fields.
def shepherd_same_key($a; $b): all(shepherd_key_fields[]; $a[.] == $b[.]);

# What differs between two keys, for a person: "label stale → churning, head a → b", or "".
def shepherd_key_changes($a; $b):
  [shepherd_key_fields[] as $f | select($a[$f] != $b[$f]) | "\($f) \($a[$f] // "none") → \($b[$f] // "none")"]
  | join(", ");

# The quiet days before the shepherd looks at a PR: Ready and not mine, waiting on someone else (a nudge); mine and
# waiting on others (a nudge), shepherd.nudge_after_days in the config, this by default.
def shepherd_ready_days: 3;
def shepherd_nudge_after_days: 7;

# Whom a status --json PR (the input) waits on, from its turn's reason: the reviewers requested, else "others".
def shepherd_waiting_on:
  .turn.reason // "" | if startswith("waiting on a review from ") then ltrimstr("waiting on a review from ") else "others" end;

# True when a status --json PR (the input) is mine, not a draft, and waiting on others for $opts.nudge_after_days
# (shepherd_nudge_after_days when missing): the nudge of my own PR. $now in seconds.
def shepherd_nudge_mine($now; $opts):
  any(.roles[]; . == "author") and (.draft | not) and .turn.who == "others"
  and $now - (.updated_at | fromdateiso8601) >= ($opts.nudge_after_days // shepherd_nudge_after_days) * 86400;

# Why the shepherd looks at a status --json PR (the input): a list of reasons, empty when it does not. $now in seconds;
# $opts: {nudge_after_days} (shepherd_nudge_after_days when missing). Bots and ignored PRs never; a superseded one not
# in v1 (its action, pr.close-superseded, comes later); a Stale one never (shepherd_housekeeping lists it); one on hold
# never (gh pr-review hold: not a priority now).
def shepherd_why($now; $opts):
  . as $p
  | ($now - (.updated_at | fromdateiso8601)) as $quiet
  | (any(.roles[]; . == "author")) as $mine
  | if (.author | shepherd_bot) or any(.flags[]?; . == "ignored") or .superseded_by != null or .label == "stale"
    or .hold != null then []
    else [
      (select(.label == "churning") | "churning"),
      (select(.label == "nit-loop") | "nit loop"),
      (select(.loop_check.decision? == "stop") | "the loop check stops the next round"),
      (select(.label == "ready" and ($mine | not) and .turn.who != "me" and $quiet >= shepherd_ready_days * 86400)
        | "ready, waiting on \(.turn.who)"),
      (select(shepherd_nudge_mine($now; $opts))
        | "waiting on \(shepherd_waiting_on) for \($quiet / 86400 | floor) days")]
    end;
def shepherd_why($now): shepherd_why($now; {});

# The PRs to look at, from status --json (the input): [{pr (the status entry), why, nudge_mine (shepherd_nudge_mine)}],
# my turn first, then in status's order. $only: a PR's URL or key to keep alone ("" for all), compared without case.
# $opts: shepherd_why's. My PR's nudge is read and drafted as the account that wrote it: status keeps one account's row
# of a PR (of two whose turn ties, the first, which may be a reviewer's) with the roles of all, so pr.account becomes
# the status account whose login is the PR's author; with none, the nudge (the last reason) is dropped. The other rules
# keep the account that listed the PR.
def shepherd_candidates($now; $only; $opts):
  [.accounts[]?.user // empty] as $accounts
  | [.prs[] | {pr: ., why: shepherd_why($now; $opts), nudge_mine: shepherd_nudge_mine($now; $opts)}
    | if .nudge_mine and (.pr.account // "") != "" and (.pr.account | ascii_downcase) != (.pr.author | ascii_downcase)
      then
        (.pr.author | ascii_downcase) as $a | ([$accounts[] | select(ascii_downcase == $a)] | first) as $u
        | if $u != null then .pr.account = $u else .why |= .[:-1] | .nudge_mine = false end
      else . end
    | select(.why != [])
    | select($only == "" or (.pr.url | ascii_downcase) == ($only | ascii_downcase)
      or (.pr.key | ascii_downcase) == ($only | ascii_downcase))]
  | to_entries | sort_by([(if .value.pr.turn.who == "me" then 0 else 1 end), .key]) | map(.value);
def shepherd_candidates($now; $only): shepherd_candidates($now; $only; {});

# Why a candidate (shepherd_candidates', the input) is one no more, from the fresh read of its PR, or null: Stale now
# ($label: its status label now, shepherd_key's), or, for the nudge of my own PR, updated since status read it
# ($updated_at: its updatedAt now, "" when unknown). $days: status's stale days.
def shepherd_moved($label; $updated_at; $days):
  def t: try fromdateiso8601 catch null;
  if $label == "stale" then "Stale now (no update for over \($days) days): Housekeeping lists it"
  elif .nudge_mine == true and ($updated_at | t) != null and ($updated_at | t) > (.pr.updated_at | t)
  then "activity since the scan (updated \($updated_at), after the status's \(.pr.updated_at)): no nudge"
  else null end;

# The Stale PRs the shepherd drafts nothing for, from status --json (the input), for a person to mute or ignore:
# {requested (my review requested, not mine), mine}, each [{key, days (since its last update), role}], in status's
# order (the most recently updated first): the same groups as the dashboard's :mute-stale (dash/src/mute_stale.rs),
# where a PR of mine that also asks my review is mine. Ignored ones are left out; a bot's PR is never Stale.
def shepherd_housekeeping($now):
  [.prs[] | select(.label == "stale" and (any(.flags[]?; . == "ignored") | not) and (.author | shepherd_bot | not))
    | {key, days: (($now - (.updated_at | fromdateiso8601)) / 86400 | floor),
      role: (if any(.roles[]; . == "author") then "author" elif any(.roles[]; . == "reviewer") then "reviewer"
        else null end)}
    | select(.role != null)]
  | {requested: map(select(.role == "reviewer")), mine: map(select(.role == "author"))};

# shepherd_housekeeping's output (the input) for a person: the lines that end a run, after an empty one, at most 10
# PRs a list; none when there is no Stale PR. $days: status's stale days.
def shepherd_housekeeping_text($days):
  def list($title):
    select(length > 0) | "  \($title) (\(length)):", (.[:10][] | "    \(.key)  \(.days) days  \(.role)"),
      (select(length > 10) | "    … and \(length - 10) more");
  select(.requested + .mine != [])
  | "", "Housekeeping: \(.requested + .mine | length) Stale PRs (no update for over \($days) days), nothing drafted for them:",
    (.requested | list("Your review requested")), (.mine | list("Yours")),
    "  Mute them from the dashboard (:mute-stale), or add them to the config's ignore list.";

# The model's reply (the input, parsed) checked against the catalog: {ok: true, proposal} or {ok: false, error}.
# $involved: the logins a nudge may re-request. Fields an action does not take are dropped.
def shepherd_check($involved):
  shepherd_catalog as $c
  | def err($m): {ok: false, error: $m};
    def text: type == "string" and (shepherd_trim | length) > 0;
    def fits: length <= shepherd_max_body;
  if type != "object" then err("the reply is not a JSON object")
  elif (.action | type) != "string" then err("no action")
  elif $c[.action] == null then err("unknown action: \(.action)")
  elif (.reason | text | not) then err("no reason")
  else $c[.action] as $a
    | if ($a.needs | index("body")) and (.body | text | not) then err("\(.action) needs a body")
    elif ($a.needs | index("body")) and (.body | fits | not) then err("the body is longer than \(shepherd_max_body)")
    elif ($a.needs | index("issue")) and ((.issue | type) != "object" or (.issue.title | text | not)
      or (.issue.body | text | not)) then err("\(.action) needs an issue with a title and a body")
    elif ($a.needs | index("issue")) and ((.issue.body | fits | not) or (.issue.title | length) > 256)
      then err("the issue is too long")
    elif .reviewers != null and ((.reviewers | type) != "array" or any(.reviewers[]; type != "string"))
      then err("reviewers must be a list of logins")
    elif (.reviewers // []) != [] and ($a.optional | index("reviewers") | not)
      then err("\(.action) takes no reviewers")
    elif any(.reviewers[]?; . as $r | $involved | index($r) | not)
      then err("reviewers not already on the PR: \([.reviewers[] | . as $r | select($involved | index($r) | not)] | join(", "))")
    else {ok: true, proposal: ({action, reason: (.reason | shepherd_trim)}
      + (if $a.needs | index("body") then {body: (.body | shepherd_trim)} else {} end)
      + (if $a.optional | index("reviewers") then {reviewers: ((.reviewers // []) | unique)} else {} end)
      + (if $a.needs | index("issue")
        then {issue: {title: (.issue.title | shepherd_trim), body: (.issue.body | shepherd_trim)}} else {} end))}
    end
  end;

# One proposal of inbox --json, from a proposal file (the input) and its path: risk is the catalog's (null for an
# action not in it). inbox adds the preview and the revision.
def shepherd_inbox_entry($path):
  {id, key: .pr.key, url: .pr.url, title: .pr.title, account, action: .proposal.action, reason: .proposal.reason,
    risk: shepherd_catalog[.proposal.action // ""].risk, created_at, state, model,
    reviewers: (.proposal.reviewers // []), issue_title: .proposal.issue.title, md_path, json_path: $path};
