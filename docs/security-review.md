# Security and correctness review

OpenMount mounts cloud storage as real filesystem volumes and handles
credentials, subprocesses, and privileged operations, so the implementation
was put through an independent, read-only adversarial code review before
release. This page documents what was reviewed, what was found, and how
each finding was fixed, so you can audit the history yourself.

The review covered four areas:

1. Mount/unmount lifecycle (process ordering, stale-mount cleanup, phase
   state machine, orphan reconciliation, wake/network handling).
2. Privileged execution (the only two admin operations: mount point
   creation under `/Volumes`, and the FUSE-T package install).
3. Secret handling (tokens, passwords, per-mount API credentials - where
   they live, what appears in logs and error surfaces).
4. Process-engine concurrency (pipe readers, waiters, task groups,
   timeout escalation).

## Review cycles

Three full review cycles ran against the complete source. Each cycle's
findings were fixed and re-verified by the next cycle; the final cycle
returned a pass with no blocking findings.

### Cycle 1 - five findings

- **S1 - failed unmount could kill a live mount.** An unmount failure
  flipped a still-mounted drive to the failed state; the next mount
  attempt would then terminate the live rclone process. Fix: a failed
  unmount with the volume still mounted keeps the drive in the mounted
  state and surfaces the failure as a warning; mount roll-back is scoped
  to the process spawned by that specific mount attempt.
- **S1 - mounts died shortly after the app quit.** Mount processes had
  pipe stdio; after the app exits, rclone's next log write hits a broken
  pipe and the process dies from SIGPIPE, leaving a stale mount. This was
  verified experimentally: pipe-stdio rclone died within seconds of the
  parent process exiting. Fix: mounts run with null stdio and log to
  per-drive files that are tailed by the app (and survive it). Both
  behaviors are pinned by permanent end-to-end mechanism checks.
- **S2 - orphan pid matching used bare substrings.** `/Volumes/Drive`
  matched the process line of `/Volumes/Drive 2`. Fix: adoption matches
  the drive's exact argv signature (remote, mount path, volname flag);
  ownership is re-verified before any signal is sent to an adopted pid.
- **S2 - overlapping wake/network health checks could double-mount.**
  Fix: the health check is single-flight, and stale entries are
  force-cleaned before remounting.
- **S2 - per-mount API credentials were visible in argv (`ps`).** Fix:
  credentials ride in environment variables; the command line stays
  clean (verified: API returns 401 without them, 200 with them).

### Cycle 2 - three findings

- **S1 - a foreign volume at a drive's mount path could be force-unmounted
  by a failed mount attempt** (for example a USB disk or DMG occupying the
  path). Fix: the mount roll-back only ever unmounts something this app
  spawned; foreign volumes are reported and left untouched. Pinned by an
  end-to-end regression: a foreign NFS mount occupies the path, the mount
  fails, and the foreign mount and its process are verified untouched.
- **S2 - missing regression tests** for the busy-unmount behavior. Fix:
  end-to-end check that holds a file open on the volume, attempts the
  unmount, and asserts the drive stays mounted with a warning while
  rclone stays alive.
- **S3 - reconciliation adopted any volume at a drive's path.** Fix:
  adoption requires a live rclone process matching the drive's argv
  signature; foreign occupants are reported as path-in-use.

### Cycle 3 - pass

The remaining finding (the reconciliation fix lacked test coverage) was
closed with the requested regressions: a second manager adopting a live
mount with pid equality, and a foreign occupant refused. Non-blocking
notes from this cycle are tracked as follow-ups.

## Verification

The fixes above are not just code-reviewed: the repository ships an
end-to-end harness (`scripts/e2e.sh`) that drives the app's own mount
manager against a real rclone binary - full mount/unmount cycles,
read/write through the volume, cache flush propagation, busy unmounts,
foreign volumes, orphan adoption, and the pipe-death/survival mechanism
checks. 25 checks plus 3 mechanism checks, all green at the reviewed
commit, alongside 37 unit tests covering the command contracts, parsers,
persistence, process engine, and privilege-escaping (including an
executed shell round-trip of the escaping logic).

## Scope notes for auditors

- Secrets (obscured passwords, OAuth tokens) live in the app's own
  `rclone.conf`, mode 0600, exactly as rclone itself stores them. That is
  a documented v1 decision; a Keychain backend is on the roadmap.
- Connection-creation passwords are passed to `rclone config create` on
  the command line, so they appear briefly in the user's own process
  listings - the same exposure as the rclone CLI itself. The README
  documents the manual alternative for stricter threat models.
- OAuth always uses rclone's built-in client (a `rclone authorize`
  limitation); custom client IDs require manual setup.
- Exactly two operations trigger the macOS admin password dialog; both
  shell commands are built from single-quoted literal arguments (tested
  against injection through an executed shell round-trip).

## Addendum 2026-11-30: multi-account feature

The multi-account drives feature (branch `feat/multi-account-drives`)
went through the same gate protocol separately: a read-only planning
pass, implementation with TDD, and a read-only review pass (verdict
PASS, one S2 and four S3 findings, all remediated in `7d34df9`).
The counts above (25 checks + 3 mechanism checks, 37 unit tests) refer
to the v0.1.0 review commit; the branch currently runs 69 unit tests
and 34 e2e checks + 3 mechanism checks, including a new shared-remote
lifecycle regression (two encrypted drives on one account remote).

Two scope additions auditors should know about:

- Account identity lookups. After a browser sign-in, OpenMount resolves
  the account's email to label the drive: it first tries rclone's own
  `config userinfo` (few backends implement it), then asks the
  provider's own API (Google Drive `about`, Dropbox
  `users/get_current_account`) with the access token in an
  Authorization header over an ephemeral URLSession (no disk cache;
  never argv, never logged), or decodes the OneDrive token locally.
  Failures degrade to a user-typed label. These are the only new
  outbound calls, all to the user's chosen provider.
- Removal refcounting. A rclone remote section is one account and can
  be shared by several drives; it is deleted only when the last drive
  using it is removed. Each encrypted drive owns its own crypt overlay
  section, allocated uniquely at save time.

## Addendum 2, 2026-11-30: drive refinements

The follow-up batch (PRs #4 and #5) adds three auditable surface
changes, reviewed by a second read-only gate pass (verdict BLOCK with
one S1 and one S2, both remediated before merge):

- OneDrive drive discovery. Sign-in now calls Microsoft Graph
  `GET /v1.0/me/drive` with the fresh access token (Authorization
  header, ephemeral URLSession, compile-time URL, never logged) to
  store `drive_id`/`drive_type`; without them rclone's onedrive backend
  refuses to mount. A failed discovery is a hard wizard error and the
  token is discarded - a remote that can never mount is never created.
- Re-authorization. "Fix sign-in" passes the fresh OAuth token to
  `rclone config update` on the command line - the same argv exposure
  as `config create`, documented in the README security notes; only
  one browser flow may run at a time (the service refuses overlaps).
- Cache relocation. Every mount gets `--cache-dir` under the app's
  Application Support (`cache/<drive-id>`, mode 700, excluded from
  Time Machine backups since it holds derived data and plaintext for
  crypt drives). Settings > Cache clears the per-drive folders and
  removes the abandoned `~/Library/Caches/rclone/{vfs,vfsMeta}` once.
