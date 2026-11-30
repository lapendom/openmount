# Manual QA: multi-account and drive refinements

Automated coverage: 79 unit tests, e2e (mount/unmount cycle, shared
remotes, legacy configs, subfolders, cache isolation) on real rclone.
What no agent can do is sign in to real cloud accounts. This script is
the remaining owner pass - about 15 minutes. Each item maps to a manual
gate from the gated plan; expected results are after each step.

## Setup

Build and run the app: `make app && open OpenMount.app` (or `make run`).
Keep a terminal open for `log stream --predicate 'subsystem ==
"org.openmount.app"' --level info` (call it the LOG). The LOG must
never show tokens, passwords, or account emails.

## M1: two accounts of one provider

1. Menu bar icon, "+", pick Google Drive, sign in with account A.
   Expected: "Signed in as <account A email>" appears; the drive row
   shows the email; a volume mounts in Finder.
2. Add another connection, same provider, "New account - sign in",
   sign in with account B.
   Expected: the wizard shows B's email; the default drive name
   distinguishes the accounts; both rows show their own email; two
   volumes in Finder.
3. Toggle each drive off and on.
   Expected: each mounts its own account's content.

## M2: reuse without a second sign-in

1. Add a connection, pick the provider from M1, choose account A in
   the "Account" picker (no browser opens), Test Connection.
   Expected: test passes; `rclone.conf` still holds ONE section for
   account A; a second drive mounts.

## M3: removal refcounting

1. Right-click one of the two drives from M2, Remove Drive.
   Expected: the confirmation says the sign-in is kept for the other
   drive; the other drive still mounts; the section survives
   (`rclone --config "$HOME/Library/Application Support/OpenMount/rclone.conf" config dump`).
2. Remove the last drive.
   Expected: the section is gone.

## M4: encrypted and plain on one account

1. Add an encrypted drive on account A (crypt enabled) and a plain
   drive on the same account (reuse picker).
   Expected: both mount; the plain drive shows the files unencrypted,
   the encrypted drive shows them through the crypt overlay.
2. Remove one.
   Expected: the other keeps working (its crypt overlay intact if it
   was the encrypted one).

## M5: re-sign-in staleness

1. Add a Google Drive, sign in as A, run Test Connection, go Back,
   "Sign in again" as B, finish, Add Drive.
   Expected: the drive mounts B's content and shows B's email; the
   stale remote section never surfaces (check `config dump` for one
   section with B's token).

## M6: offline label fallback

1. Wi-Fi off after the browser sign-in completes (turn it off right
   after the browser tab closes, before OpenMount resolves the label).
   Expected: the label field stays empty and editable; the drive still
   saves and mounts later when the network returns.

## Extra: refined drives (v0.2)

1. Subfolder: reuse an account, set "Remote folder" to a real folder
   (e.g. Photos). Expected: only that folder's contents appear in the
   volume.
2. Fix sign-in: revoke the app's access in the Google account security
   page, mount fails, right-click the drive, "Fix sign-in...", sign in
   again. Expected: the drive remounts and works.
3. OneDrive: add a OneDrive drive and sign in.
   Expected: after the browser closes, the drive discovery runs (a few
   seconds) and the wizard shows the account; the drive mounts and
   lists files. This was broken in v0.1.0 (missing drive_id). If the
   discovery cannot reach Microsoft, the sign-in shows an error and
   must be retried - a OneDrive remote without the drive cannot work,
   so this provider cannot complete fully offline (M6's label fallback
   applies to the other OAuth providers).

## Recording results

Note pass/fail per item in this file's commit or the PR. M8 (two
concurrent mounts on one shared token for 10 minutes, Dropbox) is
covered in spirit by the e2e shared-remote section; run it manually
only if you use Dropbox with two concurrent drives.
