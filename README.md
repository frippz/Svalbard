# Svalbard

A native macOS backup application, planned as a simpler alternative to Arq
Backup. It is not affiliated with Arq Backup or the Svalbard Global Seed
Vault.

**Status:** early development. The main window creates backup plans, destinations
(a folder on this Mac or on an external disk, or an Amazon S3 bucket) and backup
sets, each with its own encrypted [restic](docs/adr/0002-restic-engine.md) repository, on S3 in a
storage class chosen for it, and one encryption password kept in the Keychain. Settings can store an Amazon S3
access key in the Keychain and make Svalbard start at login. Backups run on
each backup set's schedule or on demand, and count as done only once Svalbard
has found the new snapshot in the backup set's repository. A backup set's
snapshots can be browsed, and files and folders restored from them into a new
folder, also from S3 Glacier Deep Archive after a wait. A plan can stop backing
up to a destination, and an unused destination can be removed; both keep the
backups already made. Technical feasibility
research is tracked in the [feasibility milestone](https://github.com/frippz/Svalbard/milestone/1);
what Svalbard is meant to become is in the [product scope](docs/scope.md).

## Development

Requires an Apple silicon Mac, macOS 27 and Xcode 27 or later. Run
`scripts/fetch-restic` once, which downloads the restic that the app bundles;
the build never downloads anything. Then open `Svalbard.xcodeproj`, or
build from the command line with `scripts/check`, which also fetches restic
when it is missing. Build settings live in
[`Config/`](Config/), as [CODING_STANDARDS.md](CODING_STANDARDS.md#technology-and-code)
says.

Changes reach `main` through pull requests from `agent/` branches; the
workflow, for people and coding agents alike, is in [AGENTS.md](AGENTS.md)
and the [way of working](WAY_OF_WORKING.md). Enable the Git hooks that
enforce it once per clone:

```sh
git config core.hooksPath .githooks
```

Run the gate, which tests the Claude Code guard, fetches restic when it is
missing, builds the app and runs the unit tests, or only the Markdown checks when only Markdown changed:

```sh
scripts/check          # the gate the pre-push hook requires
scripts/check --ui     # also the UI tests; they take over the screen
scripts/check --docs   # only the Markdown checks
```

The UI tests need macOS automation mode. Xcode asks to enable it the first
time; from the command line it times out until it is enabled, which needs
an administrator.

To see the menu bar extra with every section filled in, start a debug build
with the launch argument `--sample-menu-bar-status`.

Builds are ad-hoc signed; for a stable signing
identity, which Full Disk Access, Keychain grants and starting at login need,
create a gitignored `Local.xcconfig`, as [Config/Project.xcconfig](Config/Project.xcconfig)
says.

## Documentation

- [AGENTS.md](AGENTS.md): instructions and safety rules for coding agents.
- [WAY_OF_WORKING.md](WAY_OF_WORKING.md): how work moves from idea to merge.
- [CODING_STANDARDS.md](CODING_STANDARDS.md): how code and docs are written.
- [GLOSSARY.md](GLOSSARY.md): domain terms.
- [docs/backup-runner.md](docs/backup-runner.md): the design of how Svalbard
  drives restic, and which part is built.
- [docs/adr/](docs/adr/): architecture decisions.
- [docs/research/](docs/research/README.md): research findings.
- [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md): labels,
  contracts and dependencies in GitHub Issues.

## License

[MIT](LICENSE). The app bundles restic, under its own
[license](Sources/Svalbard/restic-LICENSE.txt).
