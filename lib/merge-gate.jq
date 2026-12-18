# The merge gate (lib/merge-gate.sh): whether GitHub can merge a PR as it is, read before a round costs anything.
# In: the GraphQL repository object MERGE_GATE_QUERY reads, {mergeCommitAllowed, squashMergeAllowed,
# rebaseMergeAllowed, pullRequest: {state, isDraft, mergeable, mergeStateStatus, canBeRebased, …}}. Load with
# `jq -L "$LIB_DIR" 'include "merge-gate"; …'`. Keep to jq 1.7 builtins.

include "records";

# {verdict, reason}. verdict:
#   merge    GitHub can merge it: review it. BLOCKED is here: branch protection blocks a PR that still needs its
#            approving review (the one this tool writes), or whose required checks are pending or failing, or whose
#            threads are unresolved: none of it is a git problem of the branch, and most often it is the review itself.
#            UNSTABLE (a check that is not required fails), HAS_HOOKS (GHES pre-receive hooks) and CLEAN too. A draft is
#            reviewed: draft is the author's signal, not a state of the branch (GitHub says BLOCKED, or the deprecated
#            DRAFT, for it).
#   stop     the author must change the branch first: reason conflicts (the merge commit can't be made: CONFLICTING,
#            DIRTY), behind (the head is out of date, and the base's protection requires an up-to-date branch: GitHub
#            says BEHIND only then) or rebase (rebase is the only merge method the repository allows, and the branch
#            can't be rebased without conflicts, while a merge commit could be made).
#   closed   nothing to merge: reason merged or closed.
#   unknown  GitHub has not computed it yet (it does so in the background, after a read asks: read again), or the
#            answer is not one this knows.
def merge_gate:
	(.pullRequest // {}) as $p
	| ($p.mergeStateStatus // "UNKNOWN") as $s
	| if $p.state == "MERGED" then {verdict: "closed", reason: "merged"}
	elif $p.state == "CLOSED" then {verdict: "closed", reason: "closed"}
	elif $p.state != "OPEN" then {verdict: "unknown", reason: null}
	elif $p.mergeable == "CONFLICTING" or $s == "DIRTY" then {verdict: "stop", reason: "conflicts"}
	elif $p.mergeable != "MERGEABLE" then {verdict: "unknown", reason: null}
	elif $s == "BEHIND" then {verdict: "stop", reason: "behind"}
	elif .rebaseMergeAllowed == true and .mergeCommitAllowed == false and .squashMergeAllowed == false
		and $p.canBeRebased == false then {verdict: "stop", reason: "rebase"}
	elif ["CLEAN", "UNSTABLE", "HAS_HOOKS", "BLOCKED", "DRAFT"] | index($s) then {verdict: "merge", reason: null}
	else {verdict: "unknown", reason: null}
	end;

# The marker that starts a merge-gate notice: the head it was posted for and why. A notice is a PR comment, never a
# review, so no reader of the rounds takes it for one; lifts_stop leaves it out (is_merge_notice, lib/records.jq).
def merge_notice_marker($head; $reason): "<!-- gh-pr-review:merge-gate head=\($head) reason=\($reason) -->";

# True when the comments (GitHub's REST issue comments, one array) hold a notice by $me for this head and reason:
# the author was told already, and nothing changed that the notice would say differently.
def merge_notice_posted($me; $head; $reason):
	merge_notice_marker($head; $reason) as $m
	| any(.[]; (.user.login // "") == $me and (.body | is_merge_notice)
		and (.body | split("\n")[0] | sub("\\s+$"; "")) == $m);
