# OpenMount session memory

## Task
Build OpenMount: OSS native macOS menu bar app (SwiftUI, macOS 13+, LSUIElement) that mounts
cloud storage (GDrive/S3/SFTP/OneDrive/Dropbox) as native /Volumes drives via rclone.
Repo: personal/skymount (own git repo, no remote yet). Deliverables: 6 modules per user spec.

## Verified facts (live experiments on this Mac, rclone v1.68.2, macOS 26.3)

- rclone present at /usr/local/bin/rclone (v1.68.2); brew at /opt/homebrew/bin/brew; macFUSE
  installed (/Library/Filesystems/macfuse.fs); NO fuse-t on this machine; CLT only (Swift
  6.3.3, no Xcode) -> swift build / swift test work, xcodebuild does not.
- `rclone nfsmount <remote> <mnt>` = PRIMARY kext-less backend. Unprivileged. Internally
  serve nfs (random loopback port) + mount_nfs. Process EXITS ITSELF after unmount
  ("unmount detected" + "Unmounted rclone mount"). Writes require --vfs-cache-mode
  writes|full (off/minimal => NFS read-only). Verified read+write+flush round trip.
- `rclone mount` = FUSE backend; works with macFUSE or FUSE-T (rclone docs recognize both).
  FUSE-T caveats per docs: Finder read updates modtime (may re-upload), silent RO errors.
- mount_nfs works UNPRIVILEGED (mount " (nfs, nodev, nosuid, mounted by sulthonzh)").
- Mountpoint MUST exist and be empty (missing -> "invalid file system" exit 66).
- /Volumes is root:wheel drwxr-xr-x => user CANNOT mkdir. Per-drive one-time admin prompt
  (osascript "do shell script mkdir+chown with administrator privileges"). Custom mount
  paths outside /Volumes need no admin. KEEP mountpoint dirs after unmount (avoid re-prompt).
- Unmount order: `diskutil unmount [force] <path>` FIRST (rclone exits by itself), THEN
  SIGTERM fallback. Killing rclone while mounted leaves stale NFS mount ("Unmount failed").
- RC API per mount: `--rc --rc-addr 127.0.0.1:0 --rc-user U --rc-pass P` -> log line
  "NOTICE: Serving remote control on http://127.0.0.1:PORT/" (parse). vfs/stats returns
  JSON w/ diskCache bytesUsed, uploads, metadataCache (health + UI cache stats).
  core/quit {} exits process gracefully (use only after unmount attempt / emergency).
- NFS server log line: "NOTICE: NFS Server running at 127.0.0.1:PORT" (only needed for
  reference; nfsmount handles the inner mount itself).
- OAuth: `rclone authorize <TYPE>` (drive|onedrive|dropbox) -> browser -> stdout:
  "Paste the following into your remote machine --->\n<JSON>\n<---End paste".
  ALWAYS uses rclone built-in client_id (env RCLONE_CONFIG_X_CLIENT_ID and [drive]
  section in config both IGNORED - tested). Custom client = out of scope v1 (token/client
  binding would break refresh); document manual path.
- Config CRUD non-interactive: `rclone --config <conf> config create <name> <type>
  key=value... --non-interactive [--obscure]`; `config dump` -> JSON; `config delete`;
  token JSON stored verbatim (`token = {"access_token":...}`); onedrive create with fake
  token worked OFFLINE (no network). `rclone obscure <s>` returns obscured string.
- Download URLs: https://downloads.rclone.org/version.txt -> "rclone v1.76.0" ->
  https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-osx-arm64.zip (naming is "osx",
  arm64|amd64). NO .sha256 (404) but MD5SUMS file exists in versioned dir. rclone min
  macOS 12. `rclone selfupdate` exists.
- FUSE-T: github.com/macos-fuse-t/fuse-t, latest 1.2.0, pkg asset
  "fuse-t-macos-installer-<ver>.pkg", brew: `brew install macos-fuse-t/homebrew-cask/fuse-t`
  (own tap). License: free for personal use, commercial license for EMBEDDING (we only
  detect/install system-wide + use rclone's FUSE integration; document in README).
- rclone mount flags v1.68 ground truth: --noappledouble (default TRUE), --noapplexattr,
  --volname, --umask 022, --uid 501 --gid 20, --attr-timeout 1s, --dir-cache-time 5m,
  --vfs-cache-mode off|minimal|writes|full (default off), --vfs-cache-max-age 1h,
  --vfs-cache-max-size off, --vfs-read-chunk-size 128M, --vfs-read-ahead, --vfs-write-back 5s,
  --poll-interval 1m, --transfers (global), --checkers (global). GUI app PATH lacks
  homebrew -> search explicit paths.

## Architecture decisions

- Backends: auto => nfs (zero deps, rclone's recommendation) > fuse (FUSE-T/macFUSE).
- Own rclone config: ~/Library/Application Support/OpenMount/rclone.conf chmod 600.
  Metadata JSON: .../OpenMount/config.json (drives + settings). Secrets live in rclone.conf
  (rclone native, 0600) - documented, Keychain = roadmap.
- Mount mgmt: foreground Process (no --daemon), we own lifecycle; per-mount RC with random
  basic-auth creds; unmount = diskutil then process-wait; reconcile orphans on relaunch via
  mount table + pgrep -fl rclone (match config path + mountpoint).
- Login item: SMAppService (macOS 13+); per-drive mountAtLogin handled at app launch.
- No sandbox (needs Process exec + /Volumes) - documented; ad-hoc codesign in Makefile.
- One SPM executable target "OpenMount" + test target (tests @testable import the exe).
  SwiftUI scenes: Settings + Window(add-connection) + Window(onboarding); menu bar =
  NSStatusItem + NSPopover + NSHostingView (production pattern).
- Container-only execution rule: IMPOSSIBLE here (SwiftUI/macOS SDK cannot build on Linux
  svr1 containers). Exception noted: build+test run on Mac host via CLT swift; no host
  toolchain installed by me (CLT pre-existing).

## Status
- [x] env recon + fact verification (all live-tested)
- [x] code, build (swiftc direct, 0 errors), tests (36/36 Swift Testing), e2e (11/11),
      app bundle + ad-hoc codesign + launch smoke, README, 4 commits (8db55cb head)
- [x] self-critique passes: fixed 6 defects total incl. S1 PrivilegedRunner whole-command
      shEscaping bug (would break every /Volumes admin prompt; caught by shell round-trip test)
- [x] memory: fact + lesson saved to agentmemory
- [x] gpt-planner gate: GATE-UNAVAILABLE after 2 attempts (silent worker death; then watchdog
      SIGTERM exit 143 at 15-min cap while actively working - 768KB events, no result).
      Escalated to user in final report per fail-closed protocol.
- [x] gpt-reviewer gate round 1: BLOCK with F1(S1) F2(S1) F3(S2) F4(S2) F5(S2) + notes.
      ALL remediated in commit b08f39d (F1 phase/lastError + local-spawn rollback;
      F2 null-stdio + --log-file + LogFileTail + MECH e2e checks; F3 argv-signature
      pid matching + re-verify before signals; F4 single-flight healthCheck; F5 RC
      creds via env). 37/37 tests, 11/11 e2e, 3/3 MECH checks green after fixes.
      Evidence moved into repo (.omo/gate-evidence.md) to fix external_directory.
- [x] reviewer remediation gate dispatched (cycle 1 of 2)
- [ ] reviewer round-2 verdict -> PASS then final report; BLOCK then remediate once more


## Gotchas discovered (for memory_save at completion)
- CLT 6.3.3 (macOS 26.3): SwiftPM manifest compiles fail with undefined Package.__allocating_init
  (ManifestAPI dylib mismatch). Direct swiftc with SDK works fine. XCTest absent, Swift Testing
  present with __swiftPMEntryPoint(passing:) entry + macro plugin + rpath needs.
- URL.resolvingSymlinksInPath does NOT resolve /tmp on macOS 26; realpath(3) needed.
- macOS 26.3 /Volumes is root:wheel 755 (not user-writable).
- rclone config create rejects values with \n (no key_pem inlining); sftp key_file (path) works.
- rclone authorize ignores env/config custom client ids; always built-in client.
- withTaskGroup: un-awaited child task errors are DISCARDED at scope exit; exit-wait tasks in a
  group deadlock scope exit for SIGTERM-ignoring processes -> use polling child tasks instead.
- .completeFileUntilFirstAccess missing from Data.WritingOptions in this SDK.

