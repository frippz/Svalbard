# Background execution and macOS integration

## Question

How should Svalbard run scheduled backups when its window is closed or the app
is not running, with Full Disk Access, Keychain access and native
notifications, and what is the simplest architecture that is reliable enough?
Ticket: [#5](https://github.com/frippz/Svalbard/issues/5).

In short: run Svalbard itself as a launch agent. One process keeps the
schedule, runs restic and shows the menu bar item. `launchd` starts it at login
and again after a crash, and leaves it off when the user quits. No separate
service, helper or XPC is needed.

## Sources

- `launchd.plist(5)`: the manual page of macOS 27.3 (26C62).
- Apple, Service Management:
  [`SMAppService`](https://developer.apple.com/documentation/servicemanagement/smappservice),
  [`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register()),
  [`mainApp`](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) and
  [updating helper executables](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos).
- Apple:
  [designing daemons and services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html) and
  [creating XPC services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html) (archived),
  [asking permission to use notifications](https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications),
  [`didWakeNotification`](https://developer.apple.com/documentation/appkit/nsworkspace/didwakenotification),
  [`NWPathMonitor`](https://developer.apple.com/documentation/network/nwpathmonitor),
  [common notarization issues](https://developer.apple.com/documentation/security/resolving-common-notarization-issues),
  [memberships](https://developer.apple.com/support/compare-memberships/) and the
  [macOS 27.3 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes).
- The [backup runner design](../../backup-runner.md), which leaves which
  process runs backups to this ticket.

Apple's developer forum, where most discussion of privacy access for helpers
is, refuses automated readers and was not used.

## Assumptions

- Svalbard is one user's app. Backups while nobody is logged in are not needed.
- The app has a menu bar item, so it can run without a window.
- restic is bundled and started as a child process.
- The developer has a free Apple account, with an Apple Development certificate
  but no paid membership.

## Method

Desk research, and a [prototype](prototype/) outside the app target. From the
repository root:

```sh
docs/research/0005-background-execution/prototype/run.py              # ad-hoc signed
docs/research/0005-background-execution/prototype/run.py IDENTITY NAME # with a certificate
```

[`run.py`](prototype/run.py) builds [`main.swift`](prototype/main.swift) into a
small app and registers two launch agents with `SMAppService`:

- **the app itself**, with `KeepAlive` set to `SuccessfulExit: false`, which
  starts it at registration and login, and again after a failure;
- **a command-line tool** in the same bundle, on a 15-second `StartInterval`.

Each logs whether it has Full Disk Access, can read a Keychain item the app
made, and can post a notification, then starts a child process that stands in
for restic. The script opens the app a second time, interrupts a child, kills
the app, quits it, and starts it twice. On exit it unregisters both agents and
deletes the Keychain item. Nothing is installed system-wide, and no privacy
access is granted.

Run on 2026-12-19 on an Apple silicon Mac with macOS 27.3 (26C62) and Xcode
27.3, signed ad hoc and with an Apple Development certificate. A run takes
about 40 seconds.

## Results

### The options

| Option | Runs when | After a crash | Suits Svalbard |
| --- | --- | --- | --- |
| App opened by the user | until quit or logout | stays off | no: nothing starts it |
| App as login item (`SMAppService.mainApp`) | login until quit | not documented for the main app | nearly |
| **App as launch agent** | login until quit | started again | **recommended** |
| Separate tool as launch agent | on a schedule, also after the app is quit | next scheduled time | more parts, see below |
| Launch daemon | from startup, as root, without a user | as configured | no: root, and an admin must approve it |
| XPC service in the app | while the app uses it | started on demand | no: cannot outlive the app's need for it |

**Documented**: login and approval behaviour in
[`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register()),
agents and daemons in
[designing daemons](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html),
and XPC services, which are private to the app and killed when idle, in
[creating XPC services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html).
`SMAppService` is how an app registers the first three kinds of helper; it is
not a fourth kind. The last column is this document's judgement.

### What each process could do

Both signings gave the same results. **Verified**.

| | App as agent | Tool as agent |
| --- | --- | --- |
| Started by `launchd` after `register()` | yes | yes, on its schedule |
| Read the app's Keychain item without a prompt | yes | **no**, error -25293 |
| Post a notification | yes | **no**, `UNErrorDomain` 1 |
| Process macOS holds responsible for its file access | itself | itself |
| The same for its child | the app | the tool |

- **Keychain.** The tool is another program than the one that made the item, so
  the item's access list does not include it. A shared keychain group would need
  the data protection keychain, and so a provisioning profile
  ([TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)).
  **Documented**.
- **Notifications.** The app could post only when it was registered with Launch
  Services and outside a temporary folder; before that it got the same error.
  Quiet (provisional) permission was used, which shows no prompt. **Verified**.
  A normal app in `/Applications` should not meet this. **Unverified**.
- **Full Disk Access.** No process had it, and none got it through the app's
  bundle. A child's access is judged by its parent, so a grant to Svalbard
  should also cover restic, while a separate tool would be judged on its own.
  The responsible process is **Verified**; that the grant then works is
  **Unverified**, because only the user can give it.
- **Full Disk Access in macOS 27.3.** On a new approval users can limit an app
  to chosen folders or make it ask every time, and backup apps can request an
  entitlement to keep the earlier experience
  ([release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes)).
  **Documented**. "Ask every time" would stall a backup with nobody there.

### Crash, quit and cancel

- **Crash:** `launchd` started the app again by itself. **Verified**.
- **Quit:** the app exited with 0 and stayed off. **Verified**. It starts again
  at the next login. **Documented**.
- **restic outlives the app.** After a kill and after a quit, the child kept
  running, although `launchd` is documented to kill a dead job's process group.
  **Verified**. So the app must stop restic before it quits, and look for a
  leftover restic at launch, as the
  [runner design](../../backup-runner.md#shape) already says.
- **Cancel:** the app signals its own child, and SIGINT reached it.
  **Verified**. restic's answer to SIGINT is in the
  [engine evaluation](../0001-backup-engine-evaluation/README.md#cancellation-and-interruption).
- **Opened twice:** when the agent was running, opening the app reached the
  running instance and started no second one. **Verified**. The other order does
  start a second one, which must notice the first and exit with 0.
  **Verified**. The first is then not watched by `launchd`, so a crash leaves
  it off until the next login or opening.

### Sleep, missed times and the network

- **`launchd` schedules.** `StartCalendarInterval` runs a missed job once on
  wake. `StartInterval` skips times that pass during sleep (`launchd.plist(5)`).
  **Documented**.
- **In the app** no `launchd` schedule is needed. The runner design works out
  what is due from the last finished backup, at launch, on wake and at the next
  due time, so missed times collapse into one. macOS announces wake with
  [`didWakeNotification`](https://developer.apple.com/documentation/appkit/nsworkspace/didwakenotification).
  **Documented**; sleep was not tested, to leave the developer's Mac alone.
- **Network.** `launchd` is not needed to wait for it:
  [`NWPathMonitor`](https://developer.apple.com/documentation/network/nwpathmonitor)
  reports changes to a running app. **Documented**. A working network does not
  prove that the destination answers, so the runner's own check still decides.

### Signing

| Option | Ad hoc | Free account | Paid membership |
| --- | --- | --- | --- |
| Login item or launch agent | first build only | works | works |
| Full Disk Access and Keychain kept between builds | no | should | should |
| Launch daemon | not tested | not tested | not tested |
| Notarised, for other people's Macs | no | no | yes |

- **A second ad-hoc build could not register.** `register()` failed with
  "Operation not permitted". macOS had stored the first build's code hash for
  that bundle ID, and the system log said the new build did not match it.
  Changing from ad hoc to a certificate under the same bundle ID failed in the
  same way. A second build signed with the same certificate registered.
  **Verified**.
- Notarisation needs a Developer ID certificate
  ([Apple](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)),
  which comes with the paid membership
  ([memberships](https://developer.apple.com/support/compare-memberships/)).
  **Documented**.
- That privacy access and Keychain items survive a rebuild with a certificate is
  **Unverified**.

## Limitations

- Full Disk Access was never granted, so no process was seen using it.
- Sleep, wake, logout, login and restart were not tested.
- Launch daemons and XPC services were compared from documentation only.
- The prototype is not sandboxed, and neither is Svalbard.
- Macs with several logged-in users were not considered.

## Open questions

- Does a Full Disk Access grant to Svalbard reach restic, and survive an update?
- How does a backup behave under the new "ask every time" choice, and how can
  Svalbard detect it?
- Does the user expect "Quit" to stop backups? Arq and Time Machine keep going.

## Implications

**Recommendation: Svalbard's own executable is the launch agent.**

- The bundle gets one property list with `BundleProgram` and `KeepAlive` set to
  `SuccessfulExit: false`. The app registers it when the user turns on
  automatic backups.
- One program means one Full Disk Access grant, one Keychain identity, one
  notification permission, and no messages between processes.
- Closing the window leaves the app running in the menu bar. Quitting stops
  backups until the next login, so the app must say so, and must stop a running
  restic first.
- The user can turn the agent off in System Settings. The app has to check its
  `status` and show that backups will not run.
- Development builds need a certificate, such as the free Personal Team in
  `Local.xcconfig`. Ad-hoc builds can register only once per bundle ID.

**What would make this insufficient:**

- backups must continue after the user quits the app: move the runner to a
  separate agent, which then needs its own Full Disk Access, a Keychain item it
  may read, and the app's help for notifications;
- backups must run with nobody logged in, or read other users' files: a launch
  daemon;
- APFS snapshots of our own: a root helper, see the research for
  [#4](https://github.com/frippz/Svalbard/issues/4);
- crashes in the interface that keep interrupting backups: a separate process.

## Next steps

- An ADR that Svalbard runs as its own launch agent, if a maintainer accepts
  the recommendation.
- A new issue: register the agent, show its status, and warn on quit.
- A new issue: with the developer present, grant a signed build Full Disk
  Access and check that restic gets it, that a rebuild keeps it, and what "ask
  every time" does.
