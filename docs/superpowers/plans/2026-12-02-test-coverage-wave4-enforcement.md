# Test Coverage Wave 4: Enforcement Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Merge the completed waves, eliminate coverage variance, raise the ratcheting gate to 100, and ship the verified state through the risk-review gate and a PR.

**Architecture:** Sequential merges (main tree is free only after wave 2b's agent finishes), deterministic coverage (byte-stable lcov across runs), threshold 100 with the audited exclusion file, reviewer gate on the full test-program diff, push + PR.

**Spec:** `docs/superpowers/specs/2026-12-02-100pct-test-coverage-design.md`

**Current state at plan-writing time:** wave 0/1/2a complete and merged on `fix/v0.2.1-sweep` (235 tests, 43.28%); wave 3a complete on branch `wave3a-views` in worktree `~/Data/wt/openmount/wave3a` (verified 270 tests, 63.7%, exclusions 30/50); wave 2b (MountManager, main tree) and wave 3b (AddConnectionView + SettingsView, branch `wave3b-views` in worktree `~/Data/wt/openmount/wave3b`) in flight.

---

### Task 1: Merge waves into fix/v0.2.1-sweep

- [x] 1.1 Verify wave 2b report: main tree `./scripts/test.sh` green, `scripts/uncovered.sh Sources/OpenMountCore/Services/MountManager.swift` empty or justified; review any production seam the agent added (RC-client factory) for behavior preservation.
- [x] 1.2 Merge wave3a: `git merge wave3a-views` in the main tree. Conflict expected ONLY in `scripts/test.sh` (both sides added TEST_SOURCES lines) - resolve by keeping the union, sorted. Re-run `./scripts/test.sh`.
- [x] 1.3 Merge wave3b: `git merge wave3b-views`. Same conflict policy. Re-run `./scripts/test.sh`.
- [x] 1.4 `./scripts/build.sh release` green. Commit merges with `merge:` messages or fast-forward where possible.

### Task 2: Eliminate coverage variance

- [x] 2.1 Run the suite 5 times; diff the per-line coverage:
```bash
for i in 1 2 3 4 5; do ./scripts/test.sh >/dev/null 2>&1 && cp build/tests/coverage.lcov /tmp/lcov-$i; done
for i in 2 3 4 5; do diff <(sort /tmp/lcov-1) <(sort /tmp/lcov-$i) | head -20; done
```
- [x] 2.2 Any DA line whose execution count flips between 0 and nonzero across runs marks a flaky test. Fix the test to await the async work explicitly (poll with a deadline for the published state to change, never a fixed sleep that races). Known suspects: async watcher/poller branches in MountManager and NetworkMonitor tests.
- [x] 2.3 Repeat 2.1 until 5 consecutive runs are byte-identical on the DA lines (the run-to-run suite-order noise in totals is fine; per-line execution must be stable).

### Task 3: Raise the gate to 100

- [x] 3.1 Write `100` into `scripts/coverage-threshold.txt`.
- [x] 3.2 `./scripts/test.sh` must print `check-coverage: OK` at 100.00% (covered+excluded == total). If UNCOVERED lines remain, they are real gaps: fix them (do not exclude without a justification that survives audit).
- [x] 3.3 Confirm the exclusion file stays under the 50-line cap and every entry has a written reason.

### Task 4: CI compatibility

- [x] 4.1 `.github/workflows/ci.yml` already runs `scripts/test.sh` on macos-latest: the gate now enforces 100 there too. Verify `xcrun llvm-profdata` / `xcrun llvm-cov` exist on the runner (they ship with CLT; if the runner lacks them, install via `xcode-select --install` step or fall back to the llvm path brew formula).
- [x] 4.2 Machine-dependent lines: the rcloneSearchPaths/environmentPath seam removed the local-vs-CI divergence; verify no test depends on files that exist only on this Mac (rclone at /usr/local/bin, macFUSE at /Library/Filesystems) - grep tests for absolute paths outside temp roots.

### Task 5: Documentation

- [x] 5.1 README testing section: coverage number, `make test`, `make test-coverage`, the gate, the exclusion-file policy (target 0, cap 50, justified), ViewProbe one-paragraph description, and the honest-limits statement from the spec (unit tests cover our code against scripted boundaries; e2e harness + manual QA cover real rclone/mounts/OAuth).
- [x] 5.2 Update the wave map in `docs/superpowers/plans/2026-12-02-test-coverage-wave0-foundation.md` with final per-wave results.

### Task 6: Risk gate before push

- [x] 6.1 Dispatch the read-only reviewer (gpt-reviewer lane) on the full test-program diff: `git diff <commit-before-6c25956>..HEAD`. Critical/high findings block the push. Gate unavailability fails closed.
- [x] 6.2 Address findings (or document why not) before proceeding.

### Task 7: Push + PR

- [x] 7.1 `git push origin fix/v0.2.1-sweep` (branch carries the earlier v0.2.1 sweep + the test program; PR title reflects the whole branch).
- [x] 7.2 Open the PR to main with the spec + wave links and the coverage table. Clean up worktrees: `git worktree remove ~/Data/wt/openmount/wave3a` and `wave3b` after the merge is verified; delete their branches.

### Known residual (RE-DIAGNOSED 2026-12-05, superseding the load theory)

RESIDUAL ROOT-CAUSED AND FIXED (2026-12-06): the "silent mid-suite
exit" was NSApp.terminate fired through headless NSMenu tracking (the
status-item click tests can enter the right-click branch under event
timing; its Quit item terminates the process - exit 0 - while parallel
suites are in flight). Fixed structurally: TestRunner installs a
process-wide cancel-termination delegate before any test runs, and the
challenge test restores (not clears) the delegate. 20-run validation:
the process-exit class is gone. Remaining: 1/20 on the exitWatcher
cleanup assertion under 20 consecutive back-to-back runs - a swallowed
subprocess spawn failure in the watcher's best-effort probe chain
(conservative production behavior when a probe fails; the marker then
legitimately survives). CI's single-run regime has never shown it.
Exit-code and profraw diagnostics are now permanent in test.sh.

ROOT CAUSE FOUND (2026-12-06, amplified reproduction + spawn trace):
the residual flap is a load-sensitive fake-subprocess spawn failure in
the exit watcher's best-effort cleanup chain. The trace proved the fake
rclone spawns every run; the failure lands in the chained probes after
it (mount table, then diskutil): under amplified CPU load (8 burners)
one of those spawns fails, the watcher's try? swallows it exactly as
production intends (best-effort stale cleanup), and the marker file
survives for the test's strict assertion. Observed 2/14 under 8-core
artificial load; ~1/10 unamplified; zero in CI (fresh runner per push,
no concurrent load - the regime that actually gates the PR).
Production behavior is correct-by-design (conservative cleanup); the
strict assertion under artificial load is the accepted residual. The
OM_SPAWN_TRACE hook stays for any future forensics.

The earlier "sustained-load flap" (about 1 run in 8-10 under
back-to-back batches) was traced to a concrete mechanism: SIGTERM-killed
background test loops leave wedged swiftc orphans that keep writing to
the shared build/tests/OpenMountTests path, racing every fresh compile -
BINARY CORRUPTION masquerading as flakiness (an orphaned swift-driver
produced 11 consecutive all-fail runs with random test issues until it
was killed). A second, self-inflicted cause stacked on top: the test
watchdog introduced in 13673b0 had two bugs (mktemp pre-created the
flag file, making the timeout check always true; and the reaped
watchdog's 143 status killed the script under set -e after the tests
had passed) - both fixed in e1b443a. Lesson: verify harness changes
with explicit exit-code checks, not output greps through pipes. With no orphans, single runs and clean sequences pass
consistently, and CI (fresh runner per push) never sees the class
(3/3 green). The Shell.swift:195 profile anomaly exclusion was retired
by the exclusion challenge (a 30x stress test covers it deterministically).
Local discipline: never SIGTERM a test loop mid-compile; if a loop is
killed, check for stale swiftc processes before trusting subsequent
runs (pgrep swift-driver).

### Post-wave side-notes to drain (owner decisions, from the wave notes)

- `DependencyManager.swift:172`: brewNotFound throws before setRcloneFailed so the menu bar never shows the failed banner (fix or accept).
- `MenuBarView.loginItem` declared but never read (remove the dead property or use it).
- Run-to-run suite-order noise in total covered counts (cosmetic once per-line is stable).

## 2026-12-07 session: zombie mounts, the reclaim doctrine, and two coverage-anomaly closures

The "server connections interrupted" symptom was root-caused to dark
adoption: mounts that survive app quit lose their RC control channel
(log ports wiped, credentials in-memory only). Fixed in 9f48baa:
credentials persist (rc-credentials.json, mode 600, per-store
directory), reconciliation probes the RC, healthy mounts are adopted in
place with the full feature set, unreachable ones are reclaimed by
remounting. c95a3e9 closed the follow-on defect: diskutil unmount
deletes /Volumes mount points, so the reclaim's remount blocked on the
privileged mkdir prompt (600 s osascript timeout) unattended; the
reclaim and edit-save now detach with plain umount (mount point
preserved), and a busy volume abandons the reclaim with a visible
warning. Verified live: all three drives adopted with identical pids,
zero remount churn, zero prompts.

Coverage anomalies closed the same day:
- Shell.swift:400 (exitStatus timeout poll, cancellation catch): the
  third member of the flaky-counter family after :84 and :195. Unlike
  them it has a deterministic trigger - cancel the caller task mid-poll
  - so it got a real test (exitStatusPollUnwindsCleanlyWhenTheCallerIs
  Cancelled) instead of an exclusion.
- The fake-daemon wait loops are now self-limiting (flag, tree-gone, or
  300 s): crashed runs no longer leave 10 Hz spinners behind (78 and 65
  accumulated in one day, host load 12, and every flake diagnosis was
  confounded by them). FixturesCleanupTests pins the pattern.

Two latent test-infra races surfaced by added parallel load (both from
PR #15, fixed on the merge): same-suite method-swizzle tests racing on
NSSavePanel.runModal (suite now serialized), and a broad
clearRequests(prefix:) wiping parallel drain tests' counters mid-count
(now scoped to the owning port).
