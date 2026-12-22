---
name: work-ticket
description: "Work one ticket from pick to pull request, or bring your own conflicting pull request back to mergeable with an update run. Argument: the issue number; without one, list the tickets that can be started."
disable-model-invocation: true
---

Work one ticket to an open pull request, or [give up](#giving-up) on it with
a question on the ticket. The repository, labels, the
[contract](../../../docs/agents/issue-tracker.md#contract) and the
[qualifying rules](../../../docs/agents/issue-tracker.md#qualifying-tickets)
are in the [issue tracker doc](../../../docs/agents/issue-tracker.md); run
`gh` against that repository. Permissions and checks are in
[AGENTS.md](../../../AGENTS.md).

Choose implementation details yourself, within the contract and the docs
that govern the area. Ask the developer when a choice would change the
contract or conflict with a governing doc.

## 1. Clean up

From the main checkout, run `git fetch --prune origin`. If it is on `main`
with a clean status, run `git merge --ff-only origin/main`; otherwise tell
the developer why it was left alone. Never reset, stash or switch branches.

For each other worktree on an `agent/` branch, read its merged pull request
with `gh pr list --head <branch> --state merged --json headRefOid`. When there
is one, the worktree has no local changes and its `HEAD` equals
`headRefOid`, remove it with `git worktree remove`, then `git branch -D`
(squash merges make `-d` refuse; the `headRefOid` match proves nothing is
lost). Report each worktree you keep, and why.

Done when `main` is fast-forwarded or reported, and every `agent/`
worktree is removed or reported.

## 2. Pick

Without a number, list the qualifying tickets: run the
[query](../../../docs/agents/issue-tracker.md#qualifying-tickets) in the issue
tracker doc, then check each result's body rules as it says. Also list open
`ready-for-agent` tickets assigned only to you (`--assignee @me`), such as one
back from `needs-info`. When no ticket qualifies, run the
[blocker report](../../../docs/agents/issue-tracker.md#blocker-report) and
name each held-up ticket with its open blockers and their state labels, such
as "#241 waits on #233 `ready-for-human`, #234 `ready-for-human`"; when the
report lists no ticket, say there is no `ready-for-agent` work. Stop; the
developer chooses.

With a number, read the ticket's text only through the
[contract](../../../docs/agents/issue-tracker.md#contract) command, and its
state, labels and assignees with
`gh issue view N --json state,labels,assignees`; never read its comments.
When the command prints no contract, the ticket does not qualify: give its
reason and stop. A `spec` is never worked:
refuse, and offer `/to-tickets` on it. Check each qualifying rule; if one
fails, name it, and the other assignees when it is the "no assignee" rule,
then stop. When the ticket is already assigned only to you and has an open pull
request on a branch starting `agent/<N>-`, read
`gh pr view <PR> --json mergeable`, reading again after a few seconds while
it is UNKNOWN. On CONFLICTING do an [update run](#update-run) instead of the
steps below; on MERGEABLE report that there is nothing to update; if it stays
UNKNOWN, say so and ask the developer to run again later. Then stop.

Done when one ticket is chosen, an update run is due, or you have said why
nothing can start.

## 3. Claim

Skip this when the ticket is already assigned only to you. Otherwise get
your login with `gh api user --jq .login`, run
`gh issue edit N --add-assignee <login>` and re-read the assignees. If the
command fails or you are not among them, name the login, list the other
accounts from `gh auth status`, and stop. If anyone else is also assigned,
remove yourself, name them and stop.

Done when you are the ticket's only assignee.

## 4. Worktree

Reuse a clean worktree on a branch starting `agent/<N>-`. Otherwise fetch
`origin`. The new worktree is a sibling of the main checkout, named after
its directory: `../<dir>-<N>`. If `origin` has such a branch, from an
earlier give-up, run `git worktree add ../<dir>-<N> <branch>` and continue
its commits. If not, create `../<dir>-<N>` on a new branch `agent/<N>-<slug>` from
`origin/main`, where the slug is two to four words from the title, and run
`git branch --unset-upstream`. Work from the worktree from here on.

Done when the working directory is the worktree, on the ticket's branch,
with a clean status.

## 5. Build

The ticket's [contract](../../../docs/agents/issue-tracker.md#contract) is
the work.

A documentation ticket, one that changes no application code, such as
documentation, agent instructions or a recorded decision (its content
decides this, not its kind label): edit the files directly against its
acceptance criteria.

A research ticket (`research` kind, or a contract whose deliverable is
findings): follow [Research tickets](../../../docs/agents/issue-tracker.md#research-tickets)
and the [research format](../../../docs/research/README.md). Never run an
experiment against an existing backup, a real cloud account or anything the
contract does not name as disposable; a step that needs approval waits for
the developer in the session.

Any other ticket: take the test seams from the contract; they count as
agreed with the developer. In Claude Code, first map the ticket's code:
give the `Explore` subagent the contract and ask for a **pattern map**,
under 300 words:

- for each acceptance criterion, the existing code to follow, as
  `file:line` with one line on what to copy;
- every other file a change of this kind touches, such as `Config/*.xcconfig`,
  schemes, test fixtures and entitlements.

Then read the files you will change; in the others, start from the lines
the map names and read further only where the map falls short.

Build with `tdd` at those seams, building and running single test classes
regularly. When the seams say `No automated test: <reason>`, write no tests:
verify each acceptance criterion by running the affected scenario or reading
the result, and note for the pull request how.

Commit to the current branch. Done when each acceptance criterion is met by
a commit, or noted for the pull request as one only a human can verify.

## 6. Review

Review in rounds: a round is one `code-review`, with the ticket as the spec,
and its fixes. Round 1 reviews the whole pull request against `origin/main`.
Every commit after a review gets the next round, which reviews only the
commits since the previous review: its fixed point is the `HEAD` that review
saw, or a later merge of `origin/main` when that is newer. Two kinds get no
such round: a merge of `origin/main` without conflicts, below, and a commit
that fixes only Nits and changes wording or formatting only, which gets your
re-read of it and the
[reruns AGENTS.md requires](../../../AGENTS.md#verification-and-handoff). A
commit that changes behaviour or a documented step, such as its order or a
command, is not a Nit fix. Run a due round before merging
`origin/main`; a round whose diff is empty needs no review. Give
`code-review` the findings already reported, so none repeats, and
`origin/main` as the pull request's base. A merge of
`origin/main` without conflicts needs only the
[reruns AGENTS.md requires](../../../AGENTS.md#verification-and-handoff) after
a merge; a merge with conflicts gets a round that reviews only its
resolution, with `git show --remerge-diff`. A give-up push needs no round.
A small pull request, a documentation-only diff of about 20 added and
removed lines or fewer, gets one subagent that reviews it against the coding
standards, the ticket and the defect list, tagging each finding as
`code-review` does, in place of its three axes and verifier. Instead of a
round after it, the developer re-reads its fixes, which counts as their
review, and the findings left go to the Review notes.

Fix the Important findings and commit, together with each small pre-existing
defect you saw in a file the pull request changes: one whose fix is a few
lines and changes nothing else. Both are
[within the contract](../../../docs/agents/issue-tracker.md#contract), so
fix them directly on the branch, under the current contract; a finding whose
fix needs behaviour the contract excludes stands, and one the developer
rejects in the session needs no fix. A Pre-existing finding
follows the same size and file test: fixed here when small, otherwise listed
as another defect below. Show round 1's Nits to the
developer in the session and fix one only when they ask; from round 2, note
Nits for the Review notes only. For the pull
request's Review notes, note each Nit left unfixed, each finding the
verifier drops and each finding the developer rejects, with its reason.
When round 3 or a later one has Important findings the developer has not
rejected, stop fixing,
name the bug class that keeps recurring, and ask the developer whether to
continue, change approach or [give up](#giving-up). Run the
checks that [Verification and handoff](../../../AGENTS.md#verification-and-handoff)
selects for the change, here in review, each in full at most once per
session. Apply the
[checks and rerun policy AGENTS.md requires](../../../AGENTS.md#verification-and-handoff)
for this kind of change. In Claude Code, hand the build and test
commands you selected for this step, and their reruns after review fixes, to
the `checks-runner` subagent with the worktree's path; fix from its report.
For the pull request, note each standing finding
and each pre-existing defect fixed.

List each other concrete defect you saw in material read for the ticket:
a larger pre-existing one, or one in a file
the pull request does not change. Ask the developer once which to fix here
and which to file, with your recommendation for each.

- **Fix here:**
  [change the contract](../../../docs/agents/issue-tracker.md#contract) to
  cover it, with the new brief's text approved in the session, then build and
  review it on the branch.
- **File:**
  [search first](../../../docs/agents/issue-tracker.md#searching-before-publishing).
  Comment the evidence on an open issue that covers it; otherwise file it
  with `gh issue create --label needs-triage --label <kind> --body-file -`,
  never `ready-for-agent`. Start the body with "Found while working #N."
  and give evidence: a file and line, or an issue number.

Keep ideas for the pull request's Notes.

Done when the checks pass, every Important finding is fixed, stands
because the contract excludes its fix or is rejected by the developer, the
Nits of round 1 are shown, each standing finding and pre-existing defect fixed is
noted, each unfixed Nit and dropped or rejected finding is noted for the
Review notes, each other defect is
fixed under an updated contract, filed or commented, and no commit since the
last review needs another.

## 7. Submit

Write the body with `pr-description`: `Closes #N`, the criteria only a human
can verify, any standing findings and pre-existing defects fixed, the
Review notes, and any issues filed and ideas. Run
`git push -u origin <branch>` and `gh pr create --base main`, then turn on
auto-merge with `gh pr merge <PR> --auto --squash` or the app's own switch,
unless the developer asked to review first. Report the URL and whether
auto-merge is on, and stop: GitHub merges the pull request once its checks
pass, which closes the ticket.

## Update run

In the worktree on the pull request's branch (create it from `origin` if
missing; it must be clean and contain the pull request's `headRefOid`), run
any [round](#6-review) its commits since their last review need, then
`git fetch origin` and `git merge origin/main`. Resolve each conflict so
both sides' intent survives, guided by the ticket's contract, which carries any
answer to an earlier give-up, commit the merge, do the
[review](#6-review), and run
`git push origin <branch>`.
Never rebase or force-push; if the push is rejected, tell the developer and
stop. After the push, add the [review](#6-review)'s notes to the pull
request's body: read it with `gh pr view <PR> --json body --jq .body`, add
each note to its section, creating a missing section from the
`pr-description` template, and write the whole body back with
`gh pr edit <PR> --body-file`.

Done when the push succeeds, the body carries the review's notes, and the
pull request's URL is reported.

## Giving up

Give up instead of opening a pull request when the acceptance criteria are
unclear or contradict the spec or the code, the checks cannot be made green,
or a conflict needs a judgement, and the developer cannot settle it in the
session. Commit any work in progress and push the branch, with
`GATE_SKIP="<reason>"` when it fails the
[gate](../../../AGENTS.md#the-gate); in an update run,
abort an unfinished merge and push nothing, and say in the comment if a
committed merge stays in the local worktree. Comment the specific question,
what was tried and a link to any pushed branch with
`gh issue comment N --body-file -`, then
`gh issue edit N --remove-label ready-for-agent --add-label needs-info`.
Report the comment's URL and stop.
