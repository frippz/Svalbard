---
status: accepted
---

# Run Svalbard as its own launch agent

Backups must go on when no window is open, and start at login without the
user. Svalbard's own executable is registered as a launch agent: one process
keeps the schedule, runs restic and shows the menu bar item. `launchd` starts
it at login and again after a crash. One program needs one Full Disk Access
grant, one Keychain identity and one notification permission
([findings](../research/0005-background-execution/README.md)).

- Cmd-Q closes the windows and leaves Svalbard in the menu bar, so backups go
  on. "Quit Svalbard" in the menu bar menu stops it, after a warning that
  backups stop until it is opened again or the next login. A quit request from
  outside the app quits it fully, without a warning: from the Dock, at logout
  or shutdown, for an update, or from `launchd`'s instance taking over.
- The app never unregisters its own agent to register it again, because that
  kills it. After an update, a child process does both.

## Considered Options

- **A separate background tool:** it could not read the app's Keychain item or
  post notifications in our test, and would need its own Full Disk Access.
- **A login item:** simpler to update, but Apple documents no restart after a
  crash.
- **A launch daemon:** needs a paid Apple membership and an admin's approval,
  and runs outside the user's session.
