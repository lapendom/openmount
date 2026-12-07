# Plan: Safe Unmount (pre-unmount upload drain) - 2026-12-07

Source: gpt-planner risk gate (read-only GLM-5.4), gate 01ccfb7f95bed03b, second
attempt (first timed out at 600s). Branch feat/safe-unmount, base 7cd326a.
Sponsor: issue sulthonzh/openmount#10 item 2b (maintainer self-assigned).
G0 evidence (2026-12-07, real rclone v1.68.2, darwin 26.3): POST {} to
/vfs/stats on `rclone serve nfs <localdir> --rc --vfs-cache-mode writes`
returns diskCache.uploadsInProgress and diskCache.uploadsQueued (both 0 on
the idle server). Assumption A1 holds.

## 1) Requirements

- R1 Before any non-forced unmount tears down the volume, wait for rclone's
  VFS writeback queue (vfs/stats uploadsQueued + uploadsInProgress) to reach 0.
- R2 The wait is bounded by a deadline, and the user can end it early. On
  either, the existing unmount flow proceeds unchanged and a warning is logged
  with the count still pending.
- R3 Fail open: if the queue cannot be observed (no RC port, no credentials,
  no client, stats() nil, or neither upload field present), unmount proceeds
  exactly as today.
- R4 force: true skips the drain entirely.
- R5 The user sees the drain: the row status shows the live pending count, and
  the context menu offers "Stop waiting for uploads" while a drain runs.
- R6 No new MountPhase case; the existing diskutil, exit-ladder and cleanup
  code is not modified.
- R7 100% line coverage gate holds with zero new exclusions. Only the existing
  MountManager.swift:266 range is re-derived.
- R8 No em or en dash in code, comments, tests or commit messages. Commit
  prefix feat:.

Out of scope: per-row upload counts while mounted (2a), queue detail view
(2c), mount timeout raise (item 1), adoption draining, concurrent ejectAll,
post-unmount user notice.

## 2) Assumptions

- A1 (GATED BY G0, verified above) Real rclone returns
  diskCache.uploadsQueued/uploadsInProgress for a {} POST to /vfs/stats.
- A2 Owned mounts have rcPort and rcCredentials set at mount (:154, :166).
  Adopted and external mounts do not, so they fall into R3.
- A3 In SlowTests, the default cooperative fake rclone blocks until
  <fx.root>/unmounted-flag exists (SlowTests:54), and the fake diskutil
  touches that flag on any invocation, force included (SlowTests:81-88).
  That flag is the ordering witness.
- A4 scripts/test.sh takes no filter. Every RED/GREEN checkpoint is a full run.
- A5 The stats poller fires exactly one request in the first 20s after mount.
- A6 ViewProbe extracts interpolated string-literal Label titles.

## 3) Exact change list

Dependency order: 3.1 and 3.2 (no deps), then 3.3, then 3.4, then 3.5 and
3.6, then 3.7.

3.1 Sources/OpenMountCore/Models/MountState.swift (DriveRuntime, after
cacheBytes at :43):
    var uploadsPending: Int?
(with doc comment: uploads rclone still has to send while an unmount waits
for its writeback queue to drain. Nil unless a drain is in progress.)

3.2 Sources/OpenMountCore/Services/RcloneService.swift (VFSStats, after
inUse at :135) - computed property pendingUploads: Int? returning
queued + active when at least one field is present, nil when neither.

3.3 Sources/OpenMountCore/Services/MountManager.swift:
- after :52: private(set) var uploadDrainSkips: Set<UUID> = []
- :210 signature: func unmount(_ drive: CloudDrive, force: Bool = false,
  drainDeadline: TimeInterval = 60) async
- after :216 defer, before the do: 9-line drain block (see plan text)
- after cleanupAfterUnmount (:289): drainPendingUploads + skipUploadDrain
- :299: func ejectAll(drainDeadline: TimeInterval = 60) async, :301 passes
  drainDeadline through

3.4 Sources/OpenMount/App.swift:184 -> ejectAll(drainDeadline: 10)

3.5 Components.swift DriveStatusText .unmounting case: if let pending =
runtime.uploadsPending -> "Waiting for N upload(s) ..." else existing
"Unmounting ..." label.

3.6 MenuBarView.swift row .contextMenu after Force Unmount block:
    if runtime.uploadsPending != nil {
        Button("Stop waiting for uploads") {
            mounts.skipUploadDrain(for: drive.id)
        }
    }

3.7 scripts/coverage-exclusions.txt MountManager.swift:266 entry range
re-derived (grep '?? true' authoritative after the drain insert).

Untouched: deleteDrive (:384 passes force: force), toggle (:293),
cleanupAfterUnmount, stopWatchers, exit watcher, stats poller.

## 4) Drain algorithm

drainPendingUploads(for:deadline:) async -> Int:
- guard rcPort + rcCredentials + client + first stats()?.pendingUploads else
  log info "Upload queue not observable" and return 0
- guard pending > 0 else return 0
- uploadDrainSkips.remove(id); updateRuntime uploadsPending = pending
- defer { uploadsPending = nil; uploadDrainSkips.remove(id) }
- while remaining > 0, Date() < limit, !uploadDrainSkips.contains(id):
  sleep 1s; guard stats + pendingUploads else break; update remaining
- return remaining

Runs after expectedExit.insert(id) so an rclone death during the drain is
an expected exit; the existing catch handles the stale volume.
Skip honored at first while-check. No idle delay when queue is empty. Soft
deadline: at most one sleep + one 4s request timeout overshoot. MainActor
suspends only on Task.sleep and stats().

Exit table: unobservable->0/nil/untouched/info-log; empty->0/nil/untouched;
drained->0/nil/removed; deadline->count/nil/removed/warning;
user skip->count/nil/removed/warning; stats gone mid-drain->count/nil/
removed/warning.

## 5) Tests

5.1 RcloneServiceMoreTests: P1 pendingUploadsSumsTheWritebackQueue
(parameterized nil/nil->nil, 2/nil->2, nil/1->1, 2/1->3), P2
pendingUploadsIsUnknownWithoutDiskCacheStats.

5.2 MountStateMoreTests: D1 driveRuntimeStartsWithNoPendingUploads.

5.3 MountManagerSlowTests (timing, private stub ports 47891-47899):
- T0 unmountWithAnEmptyUploadQueueProceedsWithoutDraining (PIN)
- T1 unmountWaitsForPendingUploadsBeforeTearingDownTheVolume (RED)
- T2 unmountGivesUpWaitingAtTheDrainDeadlineAndProceeds (RED)
- T3 skipUploadDrainEndsTheWaitAndProceeds (RED)
- T4 unmountProceedsWithoutWaitingWhenUploadStatsAreUnavailable (PIN)
- T5 unmountProceedsWhenUploadStatsBecomeUnavailableMidDrain (RED)
- T6 aStaleSkipRequestDoesNotShortCircuitTheNextDrain (RED)
- T7 forceUnmountSkipsTheUploadDrain (PIN)
- T8 ejectAllHonorsTheDrainDeadline (PIN)
Helpers: statsBody, statsURL, statsRequestCount, flagExists,
mountDriveWithStubbedStats. Teardown: flip stub to (0,0), await task,
removeResponse, fx.cleanup().

5.4 ComponentsViewTests: V1 driveStatusTextShowsPendingUploadsWhileUnmountWaits
(RED; expects "Waiting for 3 uploads ..." and "Waiting for 1 upload ...").

5.5 MenuBarViewTests: V2 contextMenuOffersStoppingTheUploadDrainOnlyWhile
UploadsArePending (RED), V3 stopWaitingButtonFlagsTheDrainAsSkipped (RED).

5.6 Expect 407 + 15 new test functions (18 cases with P1's four).

## 6) Implementation steps

1. G0 live contract (DONE, see header).
2. Baseline green (DONE: 407/407, coverage 4486/4486, 7cd326a).
3. Core commit 1: declarations + all tests RED; then drain + call + ejectAll
   + App.swift; re-derive exclusion via grep; green; commit
   "feat: drain pending rclone uploads before unmount".
4. UI commit 2: V1-V3 RED; 3.5 + 3.6; green; commit
   "feat: show and skip the upload drain while unmounting".
5. Manual E2E on a real rclone mount (gui-harness candidate).
6. PR + dash lints + reviewer gate.

## 7) Acceptance criteria

- AC1 All new tests pass; none removed/skipped/only-ed/weakened.
- AC2 check-coverage OK; 11 exclusions, 27 range-lines, only MountManager
  re-derived; uncovered.sh clean for the five touched core files.
- AC3 Non-forced unmount with pending > 0 does not call diskutil until a poll
  returns 0 / deadline / user skip (T1-T3).
- AC4 Unobservable stats, forced unmount, empty queue proceed without wait
  (T0, T4, T7).
- AC5 Stale skip has no effect (T6); skip flag empty after every drain.
- AC6 G0 evidence and manual E2E attached to the PR.
- AC7 Diff touches exactly: MountState.swift, RcloneService.swift,
  MountManager.swift, App.swift, Components.swift, MenuBarView.swift,
  coverage-exclusions.txt + the five test files. No em/en dash anywhere.
- AC8 Original unmount body lines 218-283, cleanupAfterUnmount, stopWatchers
  byte-identical.

## 8) Risks and rollback

R1 contract false -> G0 blocks (verified true). R2 exclusion drift ->
grep-authoritative re-derive. R3 quit latency: realistic drain-dominated
worst ~27s/drive (4s probe + 10s deadline + ~5s overshoot + diskutil +
10s exit wait); a dead-backend drive can additionally burn the pre-existing
diskutil timeout plus the exit ladder, reaching ~90s/drive (sequential
ejectAll) ->
accepted, concurrent ejectAll is a follow-up. R4 continuing writes keep queue
nonzero -> deadline fires, warning carries count. R5 stale flag ->
clear-at-drain-start (T6). R6 CI timing -> 5-10s waits vs 1s granularity,
flag/request-count witnesses, ~12s added to suite. R7 every existing unmount
test makes one refused loopback POST -> accepted (mount path already does).
R8 drain publishes ~1s per draining drive -> negligible.

Rollback: git revert of the two commits; DriveRuntime is never persisted;
no schema/config/on-disk format change; the two commits revert independently.

Side notes (flagged only): SlowTests default harness port 4242 is a commonly
used local port (pre-existing, low). "Remove Drive..." always forces (never
drains) - by design for removal.

## 9) Verification commands

./scripts/test.sh; scripts/uncovered.sh <each touched core file>;
grep -n '?? true' Sources/.../MountManager.swift (266 before, 278 after);
dash lints over diff files and commit messages; git diff --stat; byte-diff
of the untouched unmount body.

## 10) Planner disagreements with the initial design direction (adopted)

1. ejectAll defaults 60 (interactive Eject All button), only the quit path
   passes 10 - a 10s default on the interactive path would reproduce the
   data-loss the feature exists to fix.
2. Dropped cleanupAfterUnmount flag removal - dead code under the invariant;
   clear-at-drain-start covers the real hazard (T6).
3. No is-drain-running guard in skipUploadDrain (testability);
   uploadDrainSkips is private(set) for V3.
4. stats() failing mid-drain = stop waiting, proceed with last known count
   (rclone is usually gone).
5. "Stop waiting for uploads" is the only control during .unmounting by
   design; Force Unmount reappears if the volume returns to .mounted.
6. Adopted mounts still cannot drain (no rcPort/credentials) - flagged as the
   next increment after 2b.
7. No post-deadline on-screen signal - the main remaining UX gap, queued.
8. Added an info log when the queue is not observable (diagnosability).
9. Kept: no new MountPhase case, force skips drain, fail-open, 1s poll,
   single-condition menu item.
