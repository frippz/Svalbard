# Coding standards

The rules for writing and reviewing code and documentation in this
repository. The `code-review` Standards axis checks changes against this file,
and its Bugs axis reads
[What a defect looks like here](#what-a-defect-looks-like-here).
Code and documentation follow the [Simple and lean](AGENTS.md#principle)
principle.

## Writing

Write documentation, issues, code, commits and pull requests in English.
Preserve the facts of the source when rewriting or summarising text.

Use "-" where an em dash would go; never write an em dash. `scripts/check`
checks this in Markdown.

Comments explain why: the constraint, the failure that taught it, the
alternative that was tried. Leave out what the code already says.

## Documentation

Each topic has one owner; see
[Where rules live](WAY_OF_WORKING.md#where-rules-live). An owner states the
current answer. When the answer changes, rewrite the owner in place, without
a change log; Git history keeps the earlier text. A change updates the
topic's owner and every reference it affects. Other documents link to the
owner instead of repeating it. Refer to a section by an anchor link to its
heading.

Records explain past decisions and work and are not rewritten to current
guidance: an ADR, a research document, an issue or a pull request. How ADRs
change is in
[ADR format](.agents/skills/domain-modeling/ADR-FORMAT.md#changing-an-existing-adr).

A statement about how an external tool or service behaves, such as a backup
engine, macOS or S3, links its source: the vendor's documentation, a source
file at a pinned revision, or a research document that verified it.
Otherwise it is marked "unverified".

## Technology and code

- Swift 6 language mode with complete strict concurrency, SwiftUI, and
  Apple frameworks. The app targets macOS 27.
- No third-party dependencies, Swift packages included, until a ticket or
  ADR shows the need. A backup engine is chosen only by an accepted ADR.
- `Svalbard.xcodeproj` is committed and uses synchronized folders, so
  adding, moving or removing a source file needs no project change. Build
  settings live in the `Config/*.xcconfig` files, with comments; keep them
  out of the project file. Change the project file only for what an
  xcconfig cannot hold, such as a new target or scheme, and keep its
  schemes shared.
- Keep logic that needs no UI out of views, in plain types that unit tests
  can reach without launching the app.
- Never block the main actor on I/O, a subprocess or a Keychain read.
- No database, background service, helper tool or XPC service until a
  ticket or ADR shows the need.

## What a defect looks like here

Besides code that does the wrong thing, review looks first for these:

- A backup, restore, verification or prune failure is swallowed, logged
  only at debug level, or reported as success.
- Anything writes to, deletes from or locks a backup destination the user
  did not choose for that operation, or writes to a mount point whose
  volume is not mounted.
- A destructive operation, such as prune or forget, leaves no log entry, or
  runs without an explicit user action. Removing snapshots under approved
  retention rules and budget, and the prune that follows, needs no further
  action.
- A credential, encryption password or Keychain item reaches a log, an
  error message, an exported configuration or a command line visible to
  other processes.
- A configuration import drops a setting without reporting it as
  unsupported or partially translated.
- A test fixture or experiment reaches outside its disposable directory,
  or a script can run against a real backup or cloud account by default.
- A workflow runs on `pull_request_target` or `workflow_run`, gets write
  permissions on a pull request trigger, or uses an action not pinned to a
  full commit SHA.
- A test is removed or skipped, or an assertion is changed to match new
  behaviour, when neither the spec asks for it nor the pull request gives a
  reason.
- An ADR, doc or code comment the pull request adds or changes states how an
  external tool or service behaves, with neither a source nor an
  "unverified" mark.

## Interface and accessibility

- Follow the macOS Human Interface Guidelines; use system controls, SF
  Symbols and standard menus, settings and notifications before custom ones.
- Status never depends on colour alone.
- Every control has an accessibility label VoiceOver can read.
- Text keeps its contrast in both light and dark mode.
- Copy names the action and says what to do next, especially in errors:
  what failed, whether data is at risk, and what to do.
