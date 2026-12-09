# OpenMount Roadmap

## Shipped (v0.3.2, December 2026)

- ✅ NFS engine: kext-less, branded `OpenMount:` server name
- ✅ FUSE engine: opt-in for macFUSE/FUSE-T users
- ✅ Safe unmount with visible upload drain
- ✅ Credential persistence across app restarts
- ✅ Interruption-storm fix (patient soft mounts)
- ✅ Thumbnail-cheap browsing (1 MB initial chunks)
- ✅ Multi-account per provider
- ✅ Edit Drive wizard
- ✅ 455 tests, 100% line coverage, CI-enforced
- ✅ Homebrew distribution (brew install --cask sulthonzh/tap/openmount)

## Fork capabilities (in-repo, shippable only by signing forks)

- 🔧 FSKit engine: code complete in this repo. The fskit entitlement
  is kernel-enforced, and this project never enrolls in the Apple
  Developer Program, so it ships only from a fork whose operator
  brings their own Developer ID.

## Planned

- 🔜 Offline sync - files available without internet, edits sync
  on reconnect (Mountain Duck charges $49 for this alone)
- 🔜 One-click encryption wizard - rclone crypt without the terminal

## Not planned

- ❌ Windows support (macOS only, on purpose)
- ❌ Linux support (rclone already works via CLI on Linux)
- ❌ Android (completely different paradigm)
- ❌ Drive limits (free is unlimited, forever)
- ❌ Paid pricing for the core product (it is free, forever)

## How to influence the roadmap

[Open a discussion](https://github.com/sulthonzh/openmount/discussions)
or react to existing ones. Features are prioritized by community
demand. [Sponsors](https://github.com/sponsors/sulthonzh) get
priority input on feature decisions.
