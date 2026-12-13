# OpenMount Roadmap

## Shipped (v0.8.0, December 2026)

- ✅ NFS engine: kext-less, branded `OpenMount:` server name
- ✅ FUSE engine: opt-in for macFUSE/FUSE-T users
- ✅ Safe unmount with visible upload drain
- ✅ Credential persistence across app restarts
- ✅ Interruption-storm fix (patient soft mounts)
- ✅ Thumbnail-cheap browsing (1 MB initial chunks)
- ✅ Multi-account per provider
- ✅ Edit Drive wizard
- ✅ Pending-upload counts on mounted rows
- ✅ Staged mount progress: an elapsed timer on the mounting row plus
  a 180 s wait ceiling, so writeback-queue recovery reads as progress
  instead of timing out (issue #10)
- ✅ Row density pass: metadata merged, spacing tightened (issue #10)
- ✅ Finder "Refresh with OpenMount" context menu - the FinderSync
  extension (universal, embedded, sandboxed) plus the app-side observer
- ✅ Upload queue view: pending count plus per-file retries and
  failures from the rclone log, on the drive row (issue #10)
- ✅ RC hardening: no --rc-serve/--rc-web-gui/--rc-no-auth on argv,
  4xx error bodies surfaced redaction-filtered
- ✅ Crypt passwords written via authenticated loopback RC only
- ✅ Security hardening: extra-argument denylist, corrupt-config
  protection; credential and config writes moved to the authenticated
  loopback RC API (the argv-free path completed after the v0.5.0 tag
  and first ships in v0.6.0)
- ✅ App icon (contributed by @lapendom in issue #10) + the
  Brand.swift single-file rebranding surface
- ✅ Governance: code of conduct, security policy, contributor-attribution
  rules with a CI audit gate
- ✅ 100% line coverage gate, CI-enforced
- ✅ Homebrew distribution (brew install --cask sulthonzh/tap/openmount)
- ✅ Universal binary (arm64 + x86_64, one download every Mac)
- ✅ v0.7.0: the FinderSync extension actually loads - the appex built
  as a true executable with the sandbox entitlement embedded, the
  extension runtime as its entry point, and the principal class
  registered with the ObjC runtime (three stacked silent defects fixed,
  four hard-fail build gates added; the v0.6.0 menu never appeared)
- ✅ v0.7.0: health-check remounts reap the adopted rclone process
  before spawning its replacement (no more orphaned serve processes
  after network blips plus app restarts)
- ✅ v0.7.0: offline indicator on mounted drive rows - shows when this
  Mac is offline and how many uploads are waiting on this Mac
- ✅ v0.7.0: six Brand.swift fork capability switches (admin prompts,
  FUSE installer, bundled rclone, FUSE engine, unmount-on-quit
  default, mount points in app container), tested and documented in
  FORKING.md, plus automatic stored-path relocation for
  container-based forks
- ✅ v0.8.0: startup orphan sweep - stray rclone processes left by dead
  sessions retire at every launch (ppid 1 orphan check, per-signal
  re-verification, fail-closed on an unreadable mount table), validated
  end-to-end against the real rclone binary; mount points and FUSE
  remote paths containing " on " parse correctly (live mounts stay
  visible to adoption, cleanup, and the sweep's rescue check); the
  exit watcher's stale-entry cleanup fails closed and no longer
  cancels its own task mid-probe; slow-booting rclone control servers
  get a 30 s patience window; per-architecture appex build gates close
  the mixed-slice blind spot

## Fork capabilities (in-repo, shippable only by signing forks)

- 🔧 FSKit engine: code complete in this repo. The fskit entitlement
  is kernel-enforced, and this project never enrolls in the Apple
  Developer Program, so it ships only from a fork whose operator
  brings their own Developer ID.

## Planned

From real-world heavy usage (issue #10, by the contributor whose
folder-refresh action shipped in #15):

- 🔜 (optional) Batch upload comparison - spot missing files and
  size mismatches between a local and a remote folder. The interim
  path works today: `rclone check <local> <mounted> --combined -`
  (see the README FAQ)

Already shipped from the same list: safe unmount with drain, pending
upload counts, row density, Edit Drive in place, per-folder refresh
(#15), the staged mount timer with the 180 s ceiling, the upload queue
view, and the Finder "Refresh with OpenMount" context menu.

## Not planned

- ❌ Windows support (macOS only, on purpose)
- ❌ Linux support (rclone already works via CLI on Linux)
- ❌ Android (completely different paradigm)
- ❌ Drive limits (free is unlimited, forever)
- ❌ Paid pricing for the core product (it is free, forever)

## How to influence the roadmap

[Open an issue](https://github.com/sulthonzh/openmount/issues)
or react to existing ones. Features are prioritized by community
demand. [Sponsors](https://github.com/sponsors/sulthonzh) get
priority input on feature decisions.
