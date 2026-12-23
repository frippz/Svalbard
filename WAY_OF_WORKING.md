# Delivery workflow

This document is the process for humans and the owner of what no skill owns:
roles, routing, decisions, the merge stage, where rules live and terms. How
each step runs is in its skill; labels, the contract and the queries are in
[the issue tracker doc](docs/agents/issue-tracker.md).

Everything enters through intake: `/triage` turns an idea, an issue or a
research finding into a [contract](#terms), an issue whose scope, behaviour
and acceptance criteria are settled. `/work-ticket` takes a ready contract
along one straight path to a pull request, which GitHub merges once its checks
pass.

```text
┌─ INTAKE  (maintainer, /triage) ────────────────────────────────────────────┐
│ an idea, an issue, a defect, a research finding                            │
│ one ticket → /triage writes it                                             │
│ more than one → /to-spec → /to-tickets                                     │
│ a question for someone absent → needs-info                                 │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       │ contract: ready-for-agent
                                       ▼
┌─ /work-ticket N  (agent, for the developer) ───────────────────────────────┐
│ claim → worktree → build → review → open pull request, auto-merge on       │
│ out-of-scope defects → fixed here or filed, as the developer chooses       │
│ stuck → question on the ticket, needs-info                                 │
│ pull request conflicts → update run                                        │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       │ pull request
                                       ▼
┌─ MERGE  (GitHub, then a maintainer) ───────────────────────────────────────┐
│ CI green → merged                                                          │
│ /triage the issues it filed and the Ideas worth keeping                    │
└────────────────────────────────────────────────────────────────────────────┘
```

## Principles

The principle every route judges against, Simple and lean, is in
[AGENTS.md](AGENTS.md#principle).

1. **The contract is the interface.** Work is defined by an issue whose
   scope, behaviour and checkable acceptance criteria are settled. How it got
   there does not matter.
2. **Agents decide within the contract, and ask at its edges.** Agents
   choose implementation details within the contract and the governing docs.
   They ask the developer when a choice would change the contract or
   conflict with a governing doc.
3. **Humans own priorities and decisions.** Agents own everything between a
   ready ticket and its merge.
4. **One place per rule.** Each rule is stated once, in the file whose name
   says it owns it. Other files link to it.
5. **Skills are steps, and all of them are ours.** Which skills the repo
   carries is in [the skills README](.agents/skills/README.md). Skills
   adapted from upstream are changed like any other file.
6. **Enforce by check what a check can enforce.** Prose is for judgement.

## Roles

Maintainers own priorities, product decisions and acceptance. A maintainer is
a role, not a person: any developer with admin rights acting to triage, answer
`needs-info` or decide scope; write "a maintainer", not "the
maintainer". Today the one maintainer is the repository owner. Developers start the skills and own their tickets. Agents
implement and verify assigned work.

## Pipeline: idea to merged

Triage is the single intake: an idea told in free text, a bug report, a
small fix, a defect an agent found outside its ticket, or a recommended next
step from a [research](docs/research/README.md) document. Anyone filing an issue first
[searches for overlap and earlier rejection](docs/agents/issue-tracker.md#searching-before-publishing).
A maintainer runs [`/triage`](.agents/skills/triage/SKILL.md) on an idea,
an issue or the [triage queues](docs/agents/issue-tracker.md#triage) at any
time. Issue states and kinds are in
[Labels](docs/agents/issue-tracker.md#labels), and which tickets can be
started now in
[Qualifying tickets](docs/agents/issue-tracker.md#qualifying-tickets).

### Choosing a route

Work is routed by its size. Triage grills until checkable acceptance
criteria can be written without an open decision.

| Scenario | Route |
| --- | --- |
| One ticket, clear | File it as an issue; it enters triage, or a maintainer files it ready (see [State](docs/agents/issue-tracker.md#state)). |
| One ticket, fuzzy | `/triage` writes the ticket. |
| More than one ticket | `/triage` → `/to-spec` → `/to-tickets`, in one session, so the spec draws on the grilling. |

A spec is split whole; parts still undecided go back to triage. Specs live
only in issues; their durable outcomes go into their
[owners](#where-rules-live).

### Building and merging

A developer runs `/work-ticket <N>`, and its agent opens a pull request that
closes the ticket, with [auto-merge](AGENTS.md#git-workflow) on, so it merges
once its [checks](.github/workflows/) pass, without waiting for a review. A
developer who wants to review it first says so, or turns auto-merge off on the
pull request. What only a human can verify is otherwise checked after the
merge, and a problem found then is a new issue. A maintainer then runs
`/triage` on the issues the pull request filed and on the ideas worth keeping
from the Ideas section of its
[description](.agents/skills/pr-description/SKILL.md).

### Decisions

Triage, `/to-spec` and `/to-tickets` make no repo edits. Resolved terms and ADR text are
written out in the conversation, and the spec or ticket carries them. The ticket that
builds a decision carries "add glossary entry or ADR X, with this text" as an
acceptance criterion; a decision that contradicts existing code or docs gets
that change as a criterion on the same ticket or a separate one. Other
owners, such as the README's implementation status, change in the pull
request that makes them true.

## Working a ticket

This is the developer's side; what the agent does is in
[`work-ticket`](.agents/skills/work-ticket/SKILL.md).

**Starting.** In a fresh session in the main checkout, run
`/work-ticket <N>`, or run it without a number to see what you can start.
As [assignee](docs/agents/issue-tracker.md#assignees) you own the ticket
and its pull request until it is merged.

**When it moves to `needs-info`**, because your agent gave up, read the
ticket's latest comment: it names the question and links any pushed branch.
Get the answer into the issue's body, its
[contract](docs/agents/issue-tracker.md#contract), and ask a maintainer to
move the ticket back to `ready-for-agent`; then run `/work-ticket <N>`
again, and work continues on the pushed branch.

**When the pull request conflicts** after a merge to `main`, a maintainer
notifies you, for example with a pull request comment. Run
`/work-ticket <N>` again; it merges `main` in with an
[update run](.agents/skills/work-ticket/SKILL.md#update-run).

**When CI is red or a review asks for changes.** You watch your pull request
until it merges. A red check holds the merge; a review does not, so turn
auto-merge off until the changes are in. Fix it in an interactive session on
the task branch. When a fix departs from the
[ticket's contract](docs/agents/issue-tracker.md#contract), change the
contract first, with the new brief's text approved in the session.

## Where rules live

Each file owns what its name says: the README what is built and how to
build it, the glossary domain terms, CODING_STANDARDS how code and documentation are written,
the [scope](docs/scope.md) product scope, and code and configuration what
they do. Other files link to the owner instead of restating it. The owners that
are not obvious from a name:

- The principle, agent permissions, the way-of-working check and the checks
  before a pull request: [AGENTS.md](AGENTS.md).
- The repository, labels, the contract, assignees, qualifying rules, triage
  queues and dependencies: [the issue tracker doc](docs/agents/issue-tracker.md).
- How each step runs: the skill that runs it, listed in
  [the skills README](.agents/skills/README.md).
- Glossary and ADR rules: [`domain-modeling`](.agents/skills/domain-modeling/SKILL.md).
- Research findings, what was documented and what was verified:
  [`docs/research/`](docs/research/), in the
  [research format](docs/research/README.md).

## Terms

- **Contract**: what a ticket asks for. Which text that is is in
  [Contract](docs/agents/issue-tracker.md#contract).
- **Agent Brief**: the contract `triage` writes, as the issue's body,
  headed `## Agent Brief`. A new one replaces the body when the contract
  changes while the ticket is worked.
- **Test seams**: the public interfaces where a ticket's tests observe
  behaviour, such as a view, a type's public API or a script's output.
- **Research ticket**: a ticket whose deliverable is a findings document,
  and the scripts and fixtures that reproduce it, not application code. See
  [Research tickets](docs/agents/issue-tracker.md#research-tickets).
- **Owner**: the one file, or the code or configuration, that states the
  current answer for a topic.
- **Record**: a document that explains a past decision or past work: an ADR,
  a research document, or an issue or pull request with its comments.
  Records are not rewritten to current guidance.
- **Update run**: bringing your own conflicting pull request back to
  mergeable by merging `main` into it.
- **Giving up**: ending work on a ticket without a pull request because a
  human must answer a question first.

This workflow was adapted from the developer's FrontPac Intelligence project,
which adopted it from
[livingit-intelligence](https://github.com/LivingIT/livingit-intelligence);
the Swift and Xcode tooling from the developer's Headroom project. What was adopted, changed and omitted, and why, is in
[the provenance doc](docs/agents/provenance.md).
