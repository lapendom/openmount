# OpenMount - gpt-reviewer evidence package (resubmission cycle 2)

## Review context
- Round 1: BLOCK, findings F1-F5 -> all remediated (commit b08f39d), all verified fixed in round 2.
- Round 2: BLOCK, three findings -> all remediated in the current commit (see below).
- This is cycle 2 of 2 per the gate protocol. Read the round-2 verdict claims below against
  the actual code; the repo is the source of truth.

## Round-2 findings and their remediations
1. S1 "foreign volume force-unmounted by mount() catch": the catch's rollback is now gated
   on a local `spawned: LiveProcess?` set only after a successful `rclone.startMount` call
   (MountManager.mount). The "already mounted at <path>" pre-check throws BEFORE any spawn,
   so `spawned` is nil and no diskutil/unmount/kill runs: a foreign volume at a drive's
   mount path is reported as a failure and left completely untouched. Regression check in
   scripts/e2e/main.swift ("foreign volume" section): a foreign rclone NFS mount occupies
   the path, mount() must fail, the foreign mount stays in the table and its process stays
   alive - all three asserted, all passing.
2. S2 "no regression test for F1/F4": scripts/e2e/main.swift now includes the busy-unmount
   regression (holds a FileHandle open on the volume, unmount must fail, phase must stay
   .mounted, lastError must be set, rclone pid must stay alive, volume must stay mounted).
   F4's single-flight guard is code-level (healthCheckInFlight) and covered by inspection;
   its failure mode (double-mount) cannot be triggered deterministically from a single
   process without time travel.
3. S3 "reconcileAtLaunch adopts foreign mounts": adoption now requires a live rclone pid
   matching the drive's argv signature (findRclonePids); a mount present with no matching
   process is reported as "occupied by a volume that is not an OpenMount mount" instead of
   being adopted and ejectable.

## Round-2 non-blocking notes - all addressed
- Tail-before-spawn: RcloneService.startMount opens LogFileTail BEFORE spawning; a failed
  spawn stops the empty tail (no orphaned rclone).
- Log file lifecycle: log removal centralized in stopWatchers(id), which every teardown
  path runs (unmount, mount failure, exit watcher, health-check loss, deleteDrive).
- Stale "Mounted" with dead pid after failed unmount: unmount catch checks whether the
  owned process is alive; a dead server behind a live table entry is force-cleaned and
  marked failed instead of shown as Mounted.
- Test isolation: logsDirectory derives from store.directory (e2e no longer writes into
  the real user App Support).
- LogFileTail.stop close race: guarded by a `stopped` flag under the lock; handler nil'd
  before close.

## Round-3 (cycle 2) finding and its remediation
1. HIGH "S3 fix ships with no test and no run evidence": both requested e2e regressions are
   implemented and green:
   - Adoption: a second MountManager sharing store/rclone runs reconcileAtLaunch() while
     our mount is live -> .mounted, isExternal true, pid equals the live rclone pid.
     This executes the previously-untested findRclonePids/pgrep path for the true case.
   - Foreign occupant: with the foreign mount at the drive's path, reconcileAtLaunch()
     reports .failed with pid nil and isExternal false (not adopted).
   Also hardened (the reviewer's non-blocking notes 2 and 4):
   - deleteDrive only force-unmounts a path that is ours (phase was mounted, or a
     matching rclone pid exists); foreign volumes survive drive deletion untouched.
   - LogFileTail's reader callback checks `stopped` under the lock before reading,
     narrowing the close race.

## Verification evidence (fresh, after round-3 remediation)
- ./scripts/build.sh release -> "Built build/release/OpenMount (release, arm64)" (0 errors)
- ./scripts/test.sh -> "Test run with 37 tests in 5 suites passed"
- ./scripts/e2e.sh -> 25/25 checks PASS + 3 MECH-PASS:
  - full mount/unmount pipeline, RC port from tailed log, read/write, VFS flush
  - adoption via second manager (pid match) - executes findRclonePids live
  - busy unmount: phase stays .mounted, lastError set, rclone alive, volume still mounted
  - foreign volume: mount fails cleanly, foreign mount NOT unmounted, foreign process
    NOT killed, reconcileAtLaunch reports failed (not adopted)
  - MECH: pipe-stdio rclone dies after parent exit (hazard avoided by design);
    null-stdio + --log-file survives (mounts survive app quit); log file carries
    parseable notices

## Verified ground-truth facts (live experiments, rclone 1.68.2, macOS 26.3)
Unchanged from previous cycles: unprivileged kext-less rclone nfsmount; diskutil-first
unmount ordering; mount_nfs needs existing empty mountpoint; /Volumes root:wheel 755;
authorize token format + built-in client only; config create k=v + auto-obscure +
no multiline values; RC API auth 401/200 with env credentials and clean argv; FUSE-T
repo/tap/license; rclone download naming + MD5SUMS; SIGPIPE kills pipe-stdio rclone
within seconds of parent death.

## Deliberate v1 decisions (documented in README; accepted scope, not defects)
- Secrets in rclone.conf (0600, rclone-native, obscured) - Keychain on the roadmap.
- Wizard password creation via `rclone config create` argv briefly visible in the user's
  own ps (same as the rclone CLI; manual alternative documented).
- Built-in OAuth client only (verified limitation of rclone authorize).
- Auto backend resolves to NFS (rclone's recommendation).
- App Sandbox off (process exec + /Volumes; documented).
- Build via scripts/*.sh: this CLT's SwiftPM manifest compiler is broken
  (libPackageDescription.dylib missing Package init symbols, nm-verified).
