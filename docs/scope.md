# Product scope

What Svalbard is meant to become. What is built today is in the
[README](../README.md); terms are in the [glossary](../GLOSSARY.md).

Svalbard is a native macOS backup application, a simpler alternative to
Arq Backup, built first to replace the developer's own Arq installation. It
may become open source; it will not be commercial. It is independent of Arq
and of the Svalbard Global Seed Vault, and implies no affiliation with
either.

## Principles

- Reliability, simplicity, data integrity, recoverability and low
  maintenance, ahead of features, performance and convenience.
- Native macOS, Swift and SwiftUI, following platform conventions.
- An established, proven backup engine, not one of our own.
- No vendor lock-in: backups are recoverable without Svalbard.
- Minimal third-party dependencies.
- Security, credentials and destructive operations are first-class
  concerns.
- Understandable and maintainable by one developer working with coding
  agents.

## In scope, eventually

- Destinations: local filesystem, NAS (Synology in particular), Amazon S3,
  including the S3 Glacier storage classes with delayed retrieval; more
  than one destination.
- Incremental backups, deduplication, compression and client-side
  encryption.
- Automatic scheduling, inclusion and exclusion rules, and retention
  policies.
- Browsing historical snapshots and restoring individual files and
  directories.
- Backup integrity verification.
- Native notifications, Keychain for credentials, and backups that run
  without the app window open.
- Import and export of Svalbard's backup configuration.
- Import of existing Arq backup plan configuration where feasible. An
  importer reports every setting it cannot translate fully; it never drops
  one silently.

## Out of scope

- Windows and Linux.
- Commercial licensing or subscriptions.
- Full system or bare-metal recovery.
- A backup repository format of our own.
- Migrating historical Arq backup data into another repository format.
- Every available cloud storage provider.

## Open questions

These are hypotheses for research and domain modelling, not decisions:

- Which backup engine: Rustic, Restic or Kopia. Restic leads, as
  [ADR 0002](adr/0002-restic-engine.md) proposes: Rustic cuts resource
  forks and Kopia drops extended attributes
  ([fidelity spike](research/0003-filesystem-fidelity/README.md#results)).
- Whether a backup plan (a selection of files and exclusion rules) is
  separate from its destinations, each with its own schedule, retention and
  storage settings.
- Whether APFS snapshots are needed for consistent backups.
- The simplest reliable architecture for unattended backups: `launchd`,
  `SMAppService`, a helper, or XPC.

The [feasibility research](https://github.com/frippz/Svalbard/milestone/1)
investigates them.
