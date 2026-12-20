# Full Disk Access for the launch agent and restic

## Question

Does one Full Disk Access grant to Svalbard cover the restic it starts, does
the grant last across builds, and does logout end the app? Ticket:
[#44](https://github.com/frippz/Svalbard/issues/44). The
[background execution findings](../0005-background-execution/README.md) left
these open, and [ADR 0005](../../adr/0005-launch-agent.md) relies on them.

**Answer:** yes to all three. restic could read what the app could, and nothing
more. A rebuild with the same certificate kept the grant. Logout asked the app
to quit, it ended, and `launchd` started it at the next login. ADR 0005 still
holds.

New in macOS 27.3: the user can limit the grant to chosen folders. Svalbard can
notice that only by trying to read. "Ask every time" was not offered.

## Sources

- The [background execution findings](../0005-background-execution/README.md)
  and their prototype, which this test app is built from.
- Apple, [macOS 27.3 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes),
  which describe the new choices as introduced in beta 2.
- Apple Support, [If an app asks for Full Disk Access or System & App Protection
  Override](https://support.apple.com/en-us/149699), published 2026-11-16.
- The comments on the quit reasons in `AERegistry.h`, in the macOS 27.3 SDK.

## Assumptions

- The test app stands for Svalbard: not sandboxed, signed with an Apple
  Development certificate, registered with `SMAppService`, with restic inside
  its bundle.
- Two protected files stand for all that Full Disk Access protects.

## Method

[`run.py`](scripts/run.py) builds [`main.swift`](scripts/main.swift) into an app
with its own bundle ID, signs it and the pinned restic 0.20.0 inside it, and
registers the app as a launch agent. Only the instance `launchd` started ran the
tests. On request it opens three files and reads a byte of each, then starts
restic on the same files:

- a control file in the test folder, which needs no grant;
- `/Library/Application Support/com.apple.TCC/TCC.db`, a system file;
- `~/Library/Safari/Bookmarks.plist`, a file in the user's home folder.

restic ran `backup --dry-run` against a new repository in the test folder, which
does not write to the repository
([restic](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/040_backup.rst?plain=1#L322-L328)).
So no private file was copied; after a run the repository held no data files.
That it read the files is seen in its errors and byte counts.

The developer changed the grant in System Settings and logged out; the script
did the rest, one command a step:

```sh
export SVALBARD_IDENTITY=...   # a certificate's SHA-1 hash
run=docs/research/0044-full-disk-access/scripts/run.py
$run fetch && $run start
$run try        # without a grant
$run try        # after granting Full Disk Access
$run rebuild && $run try
$run try        # after removing the app from the list, adding it again and
                # limiting it to ~/Library/Safari with Choose Folder
$run state      # after logging out and in, then try again
$run cleanup
```

Run on 2026-12-20 on an Apple silicon Mac with macOS 27.3 (26C62).

## Results

Everything in this section is **Verified** unless marked otherwise.

### What the app and restic could read

| Step | Process | Control file | `TCC.db` | `Bookmarks.plist` | restic's exit |
| --- | --- | --- | --- | --- | --- |
| No grant | app | read | refused | refused | |
| | restic | read | refused | refused | 3 |
| Full grant | app | read | read | read | |
| | restic | read | read | read | 0 |
| Rebuilt, registered again | app | read | read | read | |
| | restic | read | read | read | 0 |
| Limited to `~/Library/Safari` | app | read | refused | read | |
| | restic | read | refused | read | 3 |
| After logout and login, still limited | app | read | refused | read | |
| | restic | read | refused | read | 3 |

- **One grant covers both.** Only the app was granted access. macOS named the
  app as the process responsible for restic in every step.
- **A grant and a limit worked at once,** in the running app, without starting
  it again.
- **The rebuild** changed the app's code, its version and its code hash, not its
  certificate. Nobody granted access again. restic's own hash did not change.

### "Ask every time"

The developer found no such control for Full Disk Access, so what restic sees
when nobody answers could not be tested. Apple's release notes list the option
for the new privacy settings together (**Documented**). The support page
describes it only for System & App Protection Override, as "Ask First"
(**Documented**).

What the pane offers is **Choose Folder**, which limits the grant to the folders
the user picks. It appeared when the test app was removed from the list and
added again.

### What Svalbard can detect

- **A refused read fails at once.** Every refusal was "Operation not permitted",
  within a tenth of a second. No read waited for an answer.
- **restic says which files it could not read** in its JSON output, and exits 3.
- **A limited grant looks like no grant, except to a read inside the chosen
  folders.** So one readable protected file does not prove full access.
- **A check of the folders in a backup plan should not prove access either**
  (**Unverified**: only files were passed to restic). Without a grant restic
  read the metadata of the home folder and its `Library` without an error, and
  failed only on `Library/Safari` inside them. So the errors of a real run are the
  surer sign.
- **Nothing found here tells a missing grant from a limited one.** The private
  macOS call `TCCAccessPreflight`, which reports the grant without a read, gave one answer for the life
  of a process: "denied" after the grant was given, and "granted" after it was
  limited. In a new process it said "denied" under the limited grant, though the
  chosen folder could be read. Svalbard should not use it.
- `access()` agreed with the read each time, without opening the file.

### Logout and login

1. macOS announced the logout (`willPowerOffNotification`) and, in the same
   moment, sent the app a quit request with the reason `rlgo`,
   `kAEReallyLogOut`.
2. The app accepted and ended within 0.1 seconds. It logged no signal.
3. `launchd` started it 18 seconds after it ended, at the new login. It was that
   session's first run, so `launchd` had not started it again before the logout
   finished.

"Reopen windows when logging back in" was not ticked, so macOS did not reopen
the app itself.

### Cleanup

Checked after `cleanup`: no job in `launchd`, no process, no files, and no record
in Launch Services. The privacy records were gone too: the app, built and
registered once more under the same bundle ID and certificate, was refused both
protected files again. That copy was then removed in the same way. Two things
differed from the plan:

- A Launch Services record was left when it was removed before the files. The
  script now removes it after them, which worked in each later run.
- macOS keeps a record of the agent among its background items, marked disabled,
  as it does for the prototype of #5. The only way found to delete it,
  `sfltool resetbtm`, resets the records of every app (**Unverified**, and not
  run), so it was left. `sfltool dumpbtm` shows it, but hung
  once, perhaps waiting for a password (**Unverified**).

## Limitations

- One Mac, one macOS version and one run.
- "Ask every time" was not tested, as macOS did not offer it.
- No restic was running at logout. The app accepted the quit at once, so how
  long macOS waits for an app that first stops restic is not known.
- Restart and shutdown were not tested, nor was a logout that another app
  stops.
- Revoking the whole grant while the app runs was not tested on its own.
- The rebuild was signed by the same certificate on the same Mac. A renewed
  certificate, or a later change to a Developer ID, was not tested.
- restic ran dry, so nothing was stored or restored.

## Open questions

- Does macOS keep the grant when the certificate is renewed or replaced?
- Can Svalbard get the entitlement that gives backup apps the earlier, simpler
  approval? Apple says details will follow (**Documented**, in the release
  notes).

## Implications

- **[ADR 0005](../../adr/0005-launch-agent.md) holds.** One program needs one
  grant, and logout fully quits an app that accepts the quit request.
- **The [runner design](../../backup-runner.md#a-backup-run) holds.** A missing
  or limited grant ends as exit 3, an incomplete backup with the refused files
  listed. "Operation not permitted" is the sign that access is the likely cause,
  so Svalbard can point the user to System Settings.
- **Svalbard must not say that it has Full Disk Access because one read
  worked.** It can say which files a backup could not read.
- Development builds signed with the same certificate need one grant, not one a
  build.

## Next steps

- When the first-run and backup plan screens are planned: explain Choose Folder
  to the user, and show the files a backup was refused as a problem with access.
- When [#38](https://github.com/frippz/Svalbard/issues/38) is triaged again:
  test a logout while restic runs.
