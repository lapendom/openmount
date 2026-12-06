# GUI harness (v0.2.1 sweep)

Drives the real OpenMount wizard window on this Mac and asserts
outcomes from the accessibility tree. Reproduce-then-fix: every flow
must FAIL (reproduce) on the baseline binary and PASS on the fixed
one.

## Usage

```bash
scripts/gui-harness/run.sh preflight
scripts/gui-harness/run.sh flow u1_dup_path --app build/baseline-OpenMount --expect baseline
scripts/gui-harness/run.sh all --app build/release/OpenMount --expect fixed
```

- `preflight` verifies isolation (the app runs with `CFFIXED_USER_HOME`
  under `.omo/evidence/`; the real `~/Library/Application Support/
  OpenMount/rclone.conf` hash must not change) and that no other
  instance is running (quit yours first - mounts survive).
- Flows: `u1_dup_path`, `d1_mount_failure`, `d5_missing_section`,
  `d9_crypt_test` (real rclone, bogus S3 creds / seeded stores) and
  `d4_finishing`, `d6_cancel_orphan`, `d7_cancel_alert` (OAuth via
  `stub-rclone.sh`, selected through `preferredRclonePath`).
- Evidence per flow lands in `.omo/evidence/v0.2.1/<flow>-<expect>/`
  (isolated home, flow log). Nothing touches your real store.

## Notes

- The app binary is launched directly (never via `open`, which scrubs
  the environment) so `CFFIXED_USER_HOME` applies.
- The stub `exec`s the real rclone, so process identity (pid) is
  unchanged and the app's adoption signatures keep working.
- `harness_fill_field` focuses the field and TYPES real keystrokes:
  SwiftUI TextField bindings do NOT fire from AX set-value (verified
  on macOS 26), so typing is the only reliable fill.
