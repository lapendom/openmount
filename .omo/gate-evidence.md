# OpenMount - gpt-reviewer evidence package (resubmission after remediation)

## Review context
- First review verdict: BLOCK with F1 (S1), F2 (S1), F3 (S2), F4 (S2), F5 (S2) plus
  non-blocking notes. All five findings were remediated in commit b08f39d; this is the
  remediation resubmission (cycle 1 of 2).
- Original request: open-source native macOS 13+ SwiftUI menu bar app (LSUIElement)
  mounting cloud storage (Google Drive, OneDrive, Dropbox, S3, SFTP) as native
  /Volumes volumes via rclone; menu bar popover with toggles and quick actions;
  connection wizard with OAuth capture + credential forms + rclone crypt overlay;
  VFS presets; auto-mount at login; network resilience; dependency checker (rclone,
  FUSE-T); kext-less first; safe unmount; packaging without sandbox.

## How each finding was remediated
- F1: MountManager.unmount catch now keeps `.mounted` and records `lastError`
  (new DriveRuntime field, shown as an orange warning under the status line) when the
  volume is still mounted; mount() terminates only the process spawned by THAT call
  (local `spawn` binding), and moved the isMounted stale check before any filesystem
  contact; defensive cleanup of an owned-but-alive process before a fresh spawn.
- F2: mounts now spawn with null stdio + `--log-file <App Support>/logs/<drive>.log`
  (mode 600, truncated per session, deleted at unmount), streamed through the new
  LogFileTail class. Experimentally verified: pipe-stdio rclone dies within seconds
  of parent exit (SIGPIPE on startup/poll logs), null-stdio + log-file survives -
  encoded as permanent e2e mechanism checks in scripts/e2e.sh (MECH-PASS lines).
- F3: findRclonePids now matches the drive's argv SIGNATURE
  (`remote mountPath --volname`, see RcloneService.processSignature, unit tested for
  the Drive vs Drive 2 prefix case) plus the config path; waitForExternalExit
  re-resolves ownership before SIGTERM and before SIGKILL.
- F4: healthCheck is single-flight via healthCheckInFlight; after terminate it
  re-checks the mount table and force-unmounts stale entries before remounting.
- F5: --rc-user/--rc-pass removed from argv; RCLONE_RC_USER/RCLONE_RC_PASS injected
  via the spawn environment (verified live: 401 without auth, 200 with, clean argv).
- Notes: OAuthError redacts token-shaped lines; ProcessWaiter installs the
  termination handler before the isRunning check; unbounded pipe buffers are gone
  by design (mounts no longer use pipes at all).

## Verification evidence (commands run after remediation)
- ./scripts/build.sh release -> "Built build/release/OpenMount (release, arm64)" (0 errors)
- ./scripts/test.sh -> "Test run with 37 tests in 5 suites passed"
- ./scripts/e2e.sh -> "E2E: ALL CHECKS PASSED" (11 checks: dependency detection,
  alias remote via config CRUD, NFS mount phase transitions, RC port parsed from the
  tailed log file, read/write through the volume, VFS write-back propagation, safe
  unmount, mount table cleanup, process self-exit) PLUS mechanism checks:
  "MECH-PASS: pipe-stdio rclone dies after parent exit (hazard confirmed, avoided by design)"
  "MECH-PASS: null-stdio + --log-file rclone survives parent exit (mounts survive app quit)"
  "MECH-PASS: log file carries the notices the app parses"

## Verified ground-truth facts (live experiments, rclone 1.68.2, macOS 26.3)
- rclone nfsmount = unprivileged kext-less NFS engine; process exits itself after
  unmount; writes need --vfs-cache-mode writes|full; killing rclone while mounted
  leaves stale NFS.
- mount_nfs unprivileged works; mountpoint must exist + be empty; /Volumes is
  root:wheel 755 -> one-time per-drive admin prompt (osascript mkdir+chown).
- RC API per mount: --rc + --rc-addr 127.0.0.1:0 with env RCLONE_RC_USER/PASS
  (401/200 verified), port parsed from the log line
  "Serving remote control on http://127.0.0.1:PORT/".
- rclone authorize <type> token between ---> / <---End paste; always built-in client.
- config create k=v non-interactive; multiline values rejected (sftp key_file path
  works); passwords auto-obscured; config dump -> JSON.
- FUSE-T: github macos-fuse-t/fuse-t pkg releases; brew tap
  macos-fuse-t/homebrew-cask/fuse-t; free for personal use.
- rclone downloads: version.txt -> rclone-vX-osx-<arm64|amd64>.zip + MD5SUMS.

## Deliberate v1 scope decisions (documented in README; do not block unless
the implementation of one is defective)
- Secrets in rclone.conf (0600, rclone-native, obscured passwords) - Keychain roadmap.
- Wizard passwords passed via `rclone config create` argv briefly visible in the
  user's own `ps` (same exposure as the rclone CLI itself; documented with a manual
  alternative).
- Built-in OAuth client only (custom clients cannot be injected into
  `rclone authorize` - verified; token/client binding breaks refresh).
- Auto backend resolves to NFS always (rclone's own recommendation).
- App Sandbox off (process exec + /Volumes; documented).
- Build via scripts/*.sh because this CLT's SwiftPM manifest compiler is broken
  (libPackageDescription.dylib missing Package init symbols, nm-verified).
