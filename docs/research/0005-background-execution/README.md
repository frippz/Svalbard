# Background execution and macOS integration

## Question

How should Svalbard run scheduled backups when its window is closed or the app
is not running, with Full Disk Access, Keychain access and native
notifications, and what is the simplest architecture that is reliable enough?
Ticket: [#5](https://github.com/frippz/Svalbard/issues/5).

In short: run Svalbard itself as a launch agent. One process keeps the
schedule, runs restic and shows the menu bar item. `launchd` starts it at login
and again after a crash, and leaves it off when the user quits. No separate
service, helper or XPC is needed. The weak spot: an app that is quit and then
reopened by hand is not restarted after a crash until the next login.

## Sources

- `launchd.plist(5)`: the manual page of macOS 27.3 (26C62).
- Apple, Service Management:
  [`SMAppService`](https://developer.apple.com/documentation/servicemanagement/smappservice),
  [`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register()),
  [`requiresApproval`](https://developer.apple.com/documentation/servicemanagement/smappservice/status-swift.enum/requiresapproval),
  [`mainApp`](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) and
  [updating helper executables](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos).
- Apple:
  [designing daemons and services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html) and
  [creating XPC services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html),
  and [TN2083, daemons and agents](https://developer.apple.com/library/archive/technotes/tn2083/_index.html)
  (all archived),
  [TN3137, on Mac keychains](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains),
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
for restic. The script then:

1. opens the app while `launchd`'s instance runs;
2. waits for the tool's scheduled run;
3. kills the app while its child runs, and interrupts the leftover child;
4. quits the app as a user would;
5. opens the app by hand and has `launchd` start it too, as registering from an
   open app does.

On exit it unregisters both agents, deletes the Keychain item, resets the
privacy records of its own bundle ID, and reports any step that failed. Nothing
is installed system-wide, and no privacy access is granted.

Run on 2026-12-19 on an Apple silicon Mac with macOS 27.3 (26C62) and Xcode
27.3, signed ad hoc and with an Apple Development certificate. A run takes
about 40 seconds. Three more cases were run with the same script:

- a second ad-hoc build under a bundle ID already used, by repeating `NAME`;
- a certificate build under a bundle ID first used ad hoc;
- an earlier version that built in a temporary folder and did not register the
  app with Launch Services, where the app's notifications were refused.

## Results

### The options

| Option | Runs when | After a crash | Suits Svalbard |
| --- | --- | --- | --- |
| App opened by the user | until quit or logout | stays off | no: nothing starts it |
| App as login item (`SMAppService.mainApp`) | login until quit | not documented for the main app | nearly |
| **App as launch agent** | login until quit | started again | **recommended** |
| Separate tool as launch agent | on a schedule, also after the app is quit | next scheduled time | more parts, see below |
| Launch daemon | from startup, without a user | as configured | no: an admin must approve it, and it runs outside the user's session |
| XPC service in the app | while the app uses it | started on demand | no: cannot outlive the app's need for it |

**Documented**, except the last column, which is this document's judgement:

- login items, agents and daemons in
  [`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register())
  and [designing daemons](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/DesigningDaemons.html);
- XPC services, which are private to the app and killed when idle, in
  [creating XPC services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html).

`SMAppService` is not a further option: it is how an app registers a login
item, a launch agent or a launch daemon.

### What each process could do

Both signings gave the same results. **Verified** for the app and the tool; a
login item was not tried.

| | App as agent | Tool as agent |
| --- | --- | --- |
| Started by `launchd` after `register()` | yes | yes, on its schedule |
| Read the app's Keychain item without a prompt | yes | **no**, error -25293 |
| Post a notification | yes | **no**, `UNErrorDomain` 1 |
| Process macOS holds responsible for its file access | itself | itself |
| The same for its child | the app | the tool |

- **Keychain.** The tool is another program than the one that made the item, so
  the item's access list should not include it. **Unverified** as the cause. A shared keychain group would need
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
  **Documented**. "Ask every time" may stall a backup with nobody there. **Unverified**.

The options that were not prototyped, from sources:

| | Launch daemon | XPC service |
| --- | --- | --- |
| Full Disk Access | judged on its own, like the tool (**Unverified**) | judged with the app it belongs to (**Unverified**) |
| Keychain | only file-based keychains, not the data protection keychain ([TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)) (**Documented**) | the user's keychain only when `JoinExistingSession` is set ([creating XPC services](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)) (**Documented**) |
| Notifications | cannot show any interface ([TN2083](https://developer.apple.com/library/archive/technotes/tn2083/_index.html)) (**Documented**), so it needs the app or an agent to post them (**Unverified**) | through the app (**Unverified**) |

### Crash, quit and cancel

- **Crash:** `launchd` started its instance of the app again by itself.
  **Verified**.
- **Quit:** the app exited with 0 and stayed off. **Verified**. It starts again
  at the next login. **Documented**.
- **restic outlives the app.** After a kill and after a quit, the child kept
  running. **Verified**. That is in spite of `launchd.plist(5)`, where `launchd`
  kills what is left of a dead job's process group (`AbandonProcessGroup`).
  **Documented**. So the app must stop restic before it quits, and look for a
  leftover restic at launch, as the
  [runner design](../../backup-runner.md#shape) already says.
- **Cancel:** SIGINT reached a child left over from a crash. **Verified**. The
  app can send it the same way, to its own child or to a leftover one. restic's answer to SIGINT is in the
  [engine evaluation](../0001-backup-engine-evaluation/README.md#cancellation-and-interruption).
- **Opened while the agent runs:** macOS passed the open to the running instance
  and started no second one. **Verified**.
- **Agent started while the app is open,** as when the user turns on automatic
  backups: `launchd` starts a second instance. In the prototype that instance
  asked the first to quit, waited until it was gone, and carried on as the one
  `launchd` runs. **Verified**. Without this the first keeps running
  unwatched. The first must stop a running restic before it quits, so Svalbard
  should register only when no backup runs.
- **Quit, then reopened by hand:** `launchd` did not start this instance, so
  nothing restarts it after a crash until the next login. **Unverified**; the
  script does not crash it.

### Sleep, missed times and the network

- **`launchd` schedules.** `StartCalendarInterval` runs a missed job once on
  wake. `StartInterval` skips times that pass during sleep (`launchd.plist(5)`).
  **Documented**.
- **In the app** no `launchd` schedule is needed. The runner design works out
  what is due from the last finished backup, at launch, on wake and at the next
  due time, so missed times collapse into one. macOS announces wake with
  [`didWakeNotification`](https://developer.apple.com/documentation/appkit/nsworkspace/didwakenotification).
  **Documented**; sleep was not tested, to leave the developer's Mac alone.
- **A backup running when the Mac sleeps** is covered by the
  [runner design](../../backup-runner.md#sleep-wake-and-quit): Svalbard holds
  off idle sleep while data moves, and leaves a running restic alone on wake.
- **Network.** `launchd` is not needed to wait for it:
  [`NWPathMonitor`](https://developer.apple.com/documentation/network/nwpathmonitor)
  reports changes to a running app. **Documented**. A working network does not
  prove that the destination answers, so the runner's own check still decides.

### Signing

| Option | Ad hoc | Free account | Paid membership |
| --- | --- | --- | --- |
| Launch agent | first build only (**Verified**) | works (**Verified**) | should work (**Unverified**) |
| Login item | should be as the agent (**Unverified**) | should work (**Unverified**) | should work (**Unverified**) |
| Launch daemon | needs an admin's approval (**Documented**); signing needs not found | the same | the same |
| XPC service | not registered, so signed as the app is (**Unverified**) | the same | the same |
| Full Disk Access and Keychain kept between builds | no (**Unverified**) | should (**Unverified**) | should (**Unverified**) |
| Notarised, for other people's Macs | no (**Documented**) | no (**Documented**) | yes (**Documented**) |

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
- The daemon's approval is in
  [`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register()).

## Limitations

- Full Disk Access was never granted, so no process was seen using it.
- Sleep, wake, logout, login and restart were not tested.
- Launch daemons and XPC services were compared from documentation only.
- The tool was a bare executable, signed on its own. Other packaging, such as a
  helper app with its own bundle, was not tried and may change its Keychain and
  notification results.
- The prototype is not sandboxed, and neither is Svalbard.
- Macs with several logged-in users were not considered.

## Open questions

- Does a Full Disk Access grant to Svalbard reach restic, and survive an update?
- How does a backup behave under the new "ask every time" choice, and how can
  Svalbard detect it?
- Does the user expect "Quit" to stop backups?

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
- When `launchd` starts a second instance, that one takes over from the first.
- The user can turn the agent off in System Settings
  ([`requiresApproval`](https://developer.apple.com/documentation/servicemanagement/smappservice/status-swift.enum/requiresapproval)).
  The app has to check its `status` and show that backups will not run.
- Development builds need a certificate, such as the free Personal Team in
  `Local.xcconfig`. Ad-hoc builds can register only once per bundle ID.

**What would make this insufficient:**

- backups must continue after the user quits the app: move the runner to a
  separate agent, which then needs its own Full Disk Access, a Keychain item it
  may read, and the app's help for notifications;
- an app that is quit and reopened by hand must also be restarted after a
  crash: have the app hand over to `launchd`'s instance at launch, which was not
  tried, or use a separate agent;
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
