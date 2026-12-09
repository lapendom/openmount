# OpenMount

**Your cloud drives, mounted on your Mac. Reliable.**

OpenMount mounts Google Drive, OneDrive, Dropbox, S3, and 70+ cloud
services as native volumes on macOS. Built on rclone - the most
battle-tested cloud engine that exists - with an operations layer
that actually manages mounts like infrastructure.

[![CI](https://github.com/sulthonzh/openmount/actions/workflows/ci.yml/badge.svg)](https://github.com/sulthonzh/openmount/actions)
[![Test Coverage](https://img.shields.io/badge/coverage-100%25-brightgreen)](https://github.com/sulthonzh/openmount)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-%E2%9D%A4-db61a2.svg)](https://github.com/sponsors/sulthonzh)

## Install

```bash
brew install --cask sulthonzh/tap/openmount
```

Or [download from GitHub Releases](https://github.com/sulthonzh/openmount/releases/latest).

## Why OpenMount

- **Free and unlimited.** No drive limits, no feature gates, no trial.
  Every feature works. Free forever.
- **70+ cloud providers** (anything rclone supports: Google Drive,
  OneDrive, Dropbox, S3, Backblaze, SFTP, WebDAV, and many more)
- **Multiple accounts per provider** - two Google Drives on one Mac
- **Safe unmount** - waits for rclone's upload queue to drain before
  touching the volume, with the pending count visible and the wait
  skippable
- **Zero-churn restarts** - mounts survive app quit and are re-adopted
  with full control (stats, health, graceful shutdown) on relaunch
- **Patient network behavior** - cloud latency spikes absorb into
  longer waits instead of "server connections interrupted" errors
- **Thumbnail-cheap browsing** - Finder previews cost ~1 MB each
  instead of tens of MB
- **455 tests, 100% line coverage**, CI-enforced
- **Open source, MIT licensed** - audit everything

## How OpenMount compares

| | OpenMount | Mountain Duck | ExpanDrive | CloudMounter |
|---|---|---|---|---|
| Price | **Free** | $49 + paid upgrades | Free (limited) | $29-74 |
| Drives | **Unlimited** | Unlimited | Limited | Limited |
| Providers | **70+** | ~12 | ~15 | ~12 |
| Multi-account per provider | **✓** | ✗ | ✗ | ✗ |
| Safe unmount w/ upload drain | **✓ visible + bounded** | - | - | - |
| Mounts survive app restart | **✓ with full control** | ✗ | ✗ | ✗ |
| Open source | **✓ MIT** | ✗ | ✗ | ✗ |
| Test coverage | **455 tests, 100%** | ? | ? | ? |
| Offline sync | - | ✓ | ✓ | ✓ |
| Local-disk engine | - | ✗ | ✗ | ✗ |
| macOS | ✓ | ✓ | ✓ | ✓ |
| Windows | - | ✓ | ✓ | ✓ |
| Kext required | **No** | No | No | Optional |

*Honest methodology: "-" means not documented by the vendor, not
"doesn't exist." "✗" means the vendor's own documentation says the
feature is absent. Prices checked November 2026.*

## Mount engines

OpenMount supports three mount engines per drive:

1. **NFS (default, kext-less)** - mounts as a network volume via
   rclone's NFS server. No kernel extensions, no root, no SIP changes.
   Drives appear as `OpenMount:/` (branded server name, not `localhost`).
2. **FUSE (opt-in)** - mounts as a local disk via FUSE-T or macFUSE.
   Requires installing a FUSE implementation.
3. **FSKit** - Apple's new native filesystem framework. Mounts
   as a real local disk with zero kernel extensions. Requires macOS 26+.
   

## Encryption

OpenMount supports rclone's client-side encryption (crypt): your
files are encrypted before they leave your Mac. Your cloud provider
stores ciphertext, not your data. Configure it manually via the
drive wizard (see [rclone crypt docs](https://rclone.org/crypt/)).

## QuadByte (the company behind OpenMount)

OpenMount is maintained by [QuadByte](https://github.com/quadbyte).
A paid version with additional professional features is available at
[quadbyte/openmount](https://github.com/quadbyte/openmount).

## Support OpenMount

OpenMount is free, open source, and built to be the best cloud-mount
tool on macOS. If it saves you time:

- **[♥ Sponsor on GitHub](https://github.com/sponsors/sulthonzh)** -
  $5/month keeps the CI running and the releases shipping
- **[Book a setup session](https://cal.com/quadbyte/openmount)** -
  hands-on help configuring your drives ($150/hour)
- **[Report an issue](https://github.com/sulthonzh/openmount/issues)** -
  bug reports and feature requests are how the product improves

## Contributing

OpenMount is community-driven. Feature requests and code
contributions are welcome. Contributors with merged PRs receive
the App Store version for free. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Built to be forked

OpenMount is structured for companies that want to rebrand it and
ship their own commercial product (the MIT license allows exactly
that). The entire identity - app name, bundle id, mount server name,
storage paths, download endpoints, and every performance default -
lives in one file, `Sources/OpenMountCore/Services/Brand.swift`, and
the build stamps the app bundle from it automatically. Service
surfaces are compile-enforced contracts, so a fork can swap
implementations without rewriting views.

See [REBRANDING.md](REBRANDING.md) for the complete fork guide:
what follows one file, what needs a checklist, and the license
obligations.

## Requirements

- macOS 13+ (Ventura or later)
- Apple Silicon or Intel
- rclone (installed automatically on first launch, or via brew)

## Build from source

```bash
git clone https://github.com/sulthonzh/openmount
cd openmount
./scripts/test.sh        # 455 tests, 100% coverage gate
./scripts/build.sh release
make install             # installs to ~/Applications
```

## License

MIT - use it, modify it, distribute it, build a business on it.
See [LICENSE](LICENSE).
