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

## In progress

- 🔄 FSKit engine (code complete, gated on Apple Developer Program
  enrollment — the entitlement is kernel-enforced)

## Planned (App Store / Pro version)

- 🔜 Offline sync — files available without internet, edits sync
  on reconnect (Mountain Duck charges $49 for this alone)
- 🔜 FSKit local-disk engine — drives appear as real disks, not
  network volumes (unique: no competitor has this on Mac)
- 🔜 One-click encryption wizard — rclone crypt without the terminal
- 🔜 Mac App Store distribution — $14.99 one-time, auto-updates
- 🔦 Team tier — central drive config, shared encryption keys,
  audit logging ($49/seat/year, B2B)

## Not planned

- ❌ Windows support (macOS only, on purpose)
- ❌ Linux support (rclone already works via CLI on Linux)
- ❌ Android (completely different paradigm)
- ❌ Drive limits (free is unlimited, forever)
- ❌ Subscription pricing for the core product (one-time $14.99,
  like the Mac community expects)

## How to influence the roadmap

[Open a discussion](https://github.com/sulthonzh/openmount/discussions)
or react to existing ones. Features are prioritized by community
demand. [Sponsors](https://github.com/sponsors/sulthonzh) get
priority input on feature decisions.
