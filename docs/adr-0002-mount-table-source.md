# ADR 0002: Replace mount-table text parsing with getfsstat(2)

Status: deferred (2026-12-14, oracle review after the v0.8.0
release session). The syscall refactor is the opening PR of the
next feature cycle. The escalation triggers below can promote it
to the immediate next PR.

## Context

Every mount-table consumer - reconcileAtLaunch adoption, the
startup orphan sweep's live-mount rescue, the exit watcher's
stale-entry cleanup, unmount busy checks - reads the kernel mount
table through a `/sbin/mount` subprocess and parses its text
output (RcloneService.parseMountTable). The v0.8.0 release session
found and fixed three defects in that trust chain, all in the
separator anchor between source and mount point:

1. The last-" on " anchor hid live mounts whose volume name
   contains " on " ("Skips on Ice" parsed as mount point "Ice") -
   found by the pre-release deep audit, fixed in PR #101.
2. The first-" on " replacement regressed FUSE mounts whose
   remotePath contains " on " (rclone puts the remote in the source
   column for `rclone mount`) - found by the release gate review,
   fixed in PR #103.
3. The exit watcher's cleanup gate conflated an unreadable table
   with an empty one and cancelled its own task mid-probe (PRs
   #102 and #103; the kill decision, the cleanup, and the flake
   root cause all traced to the same chain).

The parser now anchors on " on /" (kernel mount points are
absolute paths), with adversarial parser tests for volume-name,
FUSE-source, and combined cases, sweep-level rescue tests, a
real-rclone e2e leg, and a two-round gate review.

## Decision

getfsstat(2) is the right replacement and is deliberately deferred
to the next cycle rather than landed as a post-release hotfix:

1. Risk asymmetry. The residual class after the " on /" anchor is
   a single false-kill vector: OpenMount's own FUSE source
   containing " on /" - a remotePath with a cloud folder literally
   named "Work on " (trailing space). Drive names are hard-blocked
   (VolumeNameSanitizer strips "/" and trims trailing whitespace,
   so a drive-name mount point can never contain it); custom mount
   paths parse correctly under first-match; foreign/NFS lines can
   only add phantom entries (a fail-safe direction - false rescue,
   never a false kill). One absurd vector versus a structural
   refactor of the most destructive path in the app, hours after
   that path was certified: zero in-window upside, nonzero
   in-window downside.
2. The anchor space is exhausted. last-" on " breaks volume names;
   first-" on " breaks FUSE sources; first-" on /" carries the
   trailing-space residual; last-" on /" would break custom mount
   paths containing " on /". There is no fourth text anchor.
   Proving a failure class unfixable within an approach argues for
   a designed replacement (seam, ADR, fresh review), not a fourth
   parser patch shipped at 1am.
3. The cost is test-harness-shaped, not production-shaped. The
   production blast radius is one call site (RcloneService.swift,
   the Shell.run(binaries.mount, ...) probe). But the syscall
   cannot be faked through the binaries injection: roughly 35-40
   fake-mount sites across five test files, six parser unit tests,
   and the retry/timeout battery all assume the subprocess. The
   refactor needs a MountTableSource seam and rewired fakes - a
   focused half-day of TDD, not a late-night patch.
4. Precedent: OpenMountFS/OpenMountVolume.swift already calls
   statfs() directly - the syscall path is established practice
   here.
5. A patch release whose only content is an internal refactor with
   zero user-visible change re-opens v0.8.0's signed-off evidence
   chain and burns a release slot. Patch releases carry things
   users can feel.

## Design sketch for the next cycle

- Introduce `MountTableSource` as a seam on RcloneService; the
  default implementation calls `getfsstat64(MNT_NOWAIT)` and maps
  the statfs array to MountEntry (f_mntfromname -> source,
  f_mntonname -> mount point, f_fstypename -> fileSystem).
- Drop `mount` from the table path; `umount`, `diskutil`, and
  `mount_nfs` stay subprocesses (they are actions, not reads).
- Tests inject a fake MountTableSource instead of fake mount
  binaries; the sweep/watcher/reconcile batteries carry over.
- Transition validation: a test runs the real `/sbin/mount` and
  cross-checks the parsed entry count against getfsstat on the
  live machine - the syscall as test oracle, proving parser ==
  syscall on real tables before the swap.
- Side benefit: no subprocess spawn per probe (startup, per-orphan
  re-verification, exit-watcher cleanup, busy checks).

## Escalation triggers (any one promotes getfsstat to the immediate next PR)

- Fourth-defect rule: any observed mount-table misparse (user
  report, log evidence, or test failure). The parser is never
  patched a fourth time; the fourth defect lands the syscall.
- The ambiguity detector (the interim hardening below) fires in
  the wild, even once.
- macOS changes `/sbin/mount` output format (caught by the
  transition canary).
- Any new feature adds a mount-table call site: the seam lands
  first. New consumers are built against MountTableSource, never
  against the parser.
- An app-container/sandboxed build becomes real: it would restrict
  spawning /sbin/mount while getfsstat keeps working.

## Interim hardening (this week, not a release blocker)

An ambiguity guard in parseMountTable: when a line's head contains
more than one " on /" occurrence - the exact, complete signature
of the residual class - keep the current first-match parse
(identical behavior for every unambiguous line, so v0.8.0's
gate-reviewed evidence stays valid) and emit a structured
Log.mount warning carrying the raw line. The invisible epsilon
risk becomes a loud signal that trips the fourth-defect rule.

## Residual-class accounting (correction of an overstated comment)

The RcloneService parser comment claims "no sanitizer-validated
drive name or remote subfolder can produce" the ambiguity. Drive
names: true, hard-blocked. remotePath: only absurd, not blocked -
sanitizedRemotePath edge-trims; it does not sanitize content.
Custom mount paths (ConfigStore) are free-form input the sanitizer
doctrine does not cover, though they parse correctly under
first-match today. The comment is corrected in this ADR's commit;
the guard above is the detector for all three.
