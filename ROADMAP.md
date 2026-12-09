# OpenMount Roadmap

## Shipped (v0.4.1, December 2026)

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
- ✅ Security hardening: credentials off the command line, extra-argument
  denylist, corrupt-config protection
- ✅ First app icon + the Brand.swift single-file rebranding surface
- ✅ Governance: code of conduct, security policy, contributor-attribution
  rules with a CI audit gate
- ✅ 100% line coverage gate, CI-enforced
- ✅ Homebrew distribution (brew install --cask sulthonzh/tap/openmount)

## Fork capabilities (in-repo, shippable only by signing forks)

- 🔧 FSKit engine: code complete in this repo. The fskit entitlement
  is kernel-enforced, and this project never enrolls in the Apple
  Developer Program, so it ships only from a fork whose operator
  brings their own Developer ID.

## Planned

From real-world heavy usage (issue #10, by the contributor whose
folder-refresh action shipped in #15):

- 🔜 Writeback queue view - the drive row already shows pending
  upload counts; a tools view lists queued files, retry state, and
  failure reasons, with the drain-before-eject check
- 🔜 (optional) Batch upload comparison - spot missing files and
  size mismatches between a local and a remote folder
- 🔜 Finder "Refresh with OpenMount" context menu - the app-side
  observer (distributed notifications) is in place; the sandboxed
  FinderSync extension that posts the requests is the remaining piece

Already shipped from the same list: safe unmount with drain, pending
upload counts, row density, Edit Drive in place, per-folder refresh
(#15), and the staged mount timer with the 180 s ceiling.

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
