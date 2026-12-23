# Workflow provenance

Where this repository's way of working comes from, and where it departs from
its sources. The developer's FrontPac Intelligence project is the authority
on the agentic workflow; the developer's Headroom project on Swift and Xcode
tooling; this project's requirements override both.

## Adopted from FrontPac Intelligence

- The [Simple and lean](../../AGENTS.md#principle) principle, the
  way-of-working check and the one-owner-per-rule documentation model.
- The [pipeline](../../WAY_OF_WORKING.md#pipeline-idea-to-merged): `/triage`
  as single intake, `/to-spec` and `/to-tickets` for larger work,
  `/work-ticket` from contract to pull request.
- GitHub Issues as the tracker: the state and kind labels, the contract
  permission check, native dependencies and the qualifying query, in the
  [issue tracker doc](issue-tracker.md).
- The skills, with their upstream provenance, in
  [`.agents/skills/`](../../.agents/skills/README.md).
- The local gate whose pass the `pre-push` hook requires, and `GATE_SKIP`
  when giving up.

## Adopted from Headroom

- Swift-flavoured `tdd`, `codebase-design` and `pr-description` wording.
- The Git hooks: no commits or pushes to `main`, fast-forward-only pushes,
  Conventional Commits; the Claude Code guard against skipping them.
- The `checks-runner` agent, the untrusted-input rules, SHA-pinned CI
  actions with read-only permissions, and Dependabot for actions.
- Coding standards' shape: a defect list specific to the app, and macOS
  interface and accessibility rules.

## Changed

- **Auto-merge instead of a maintainer's merge.** The developer chose to have
  GitHub merge each agent pull request once its checks pass, to speed up
  development.
- **Committed project instead of XcodeGen.** The developer chose to commit
  `Svalbard.xcodeproj`. It uses synchronized folders, so source files need
  no project edits, and build settings live in commented `Config/*.xcconfig`
  files, which keeps the reviewable-diff benefit XcodeGen gave Headroom
  without the extra tool.
- **Swift 6 with complete strict concurrency**, where Headroom uses Swift
  5.9 with minimal checking: a new codebase has no migration cost.
- **Ad-hoc signing** with an optional gitignored `Local.xcconfig`, where
  Headroom commits a team: no paid membership yet, and a public repository
  keeps signing identities out.
- **The gate in shell and Python** (`scripts/check`, `scripts/check-docs.py`)
  instead of Node, since the project has no Node.
- **UI tests opt-in locally** (`scripts/check --ui`), always run in CI: they
  take over the screen and need macOS automation mode.
- **Safety rules** for backup data, cloud costs and public-repository
  hygiene, which neither source has.
- **A `research` kind**, [research tickets](issue-tracker.md#research-tickets)
  with approval gates, and the [research format](../research/README.md).

## Omitted

- From FrontPac Intelligence: design boards and the rendered check against
  them, the news feed, the meeting-issue scout and UX reviewer agents, the
  database, deployment and Azure permissions. None applies to a local macOS
  app.
- From Headroom: the Swift package for a UI-free core, `build.sh`,
  `version.sh` and the release workflow. They return when a ticket needs
  them: a core worth testing without the app, or a first release.
