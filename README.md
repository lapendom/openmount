<p align="center">
  <img src="docs/brand/icon-256.png" width="128" height="128" alt="OpenMount" />
</p>

<h1 align="center">OpenMount</h1>

<p align="center">
  <strong>Your cloud drives, mounted on your Mac. Reliable.</strong>
</p>

<p align="center">
  OpenMount mounts Google Drive, OneDrive, Dropbox, S3, and SFTP as
  native volumes under /Volumes. Built on rclone - the most
  battle-tested cloud engine that exists - with an operations layer
  that actually manages mounts like infrastructure.
</p>

<p align="center">
  <a href="https://github.com/sulthonzh/openmount/actions/workflows/ci.yml"><img src="https://github.com/sulthonzh/openmount/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/sulthonzh/openmount"><img src="https://img.shields.io/badge/coverage-100%25-brightgreen" alt="Test Coverage" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
  <a href="https://github.com/sponsors/sulthonzh"><img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-db61a2.svg" alt="GitHub Sponsors" /></a>
</p>

<p align="center">
  <img src="docs/screenshots/popover.png" width="356" alt="The OpenMount menu bar popover: three drives mounted over NFS with live VFS cache usage" />
</p>

<p align="center">
  <code>brew install --cask sulthonzh/tap/openmount</code>
</p>

<p align="center">
  or <a href="https://github.com/sulthonzh/openmount/releases/latest">download from GitHub Releases</a>
</p>

> **Manual download note:** the binary is ad-hoc signed (this project
> never enrolls in the Apple Developer Program). On first launch use
> System Settings > Privacy & Security > "Open Anyway", or clear the
> quarantine flag once: `xattr -dr com.apple.quarantine OpenMount.app`.
> The brew install needs no such step - the cask clears quarantine at
> install time with a disclosure (sha256-pinned, built by public CI).


## Why OpenMount

- **Free and unlimited.** No drive limits, no feature gates, no trial.
  Every feature works. Free forever.
- **5 wizard providers, 30+ services** (Google Drive, OneDrive,
  Dropbox, S3-compatible covering 30+ services including AWS, Cloudflare
  R2, and Wasabi, plus SFTP for any SSH server). rclone itself
  supports 56+ other backends (count at the provider matrix's
  verified rclone snapshot; OpenMount installs current rclone, so
  backends added since work too); the OpenMount wizard does not set
  them up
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
- A 100% line-coverage test gate, CI-enforced on every PR
- **Open source, MIT licensed** - audit everything

## How OpenMount compares

| | OpenMount | Mountain Duck | ExpanDrive | CloudMounter |
|---|---|---|---|---|
| Price | **Free** | $5.99/mo or $59.99/yr (App Store); $49 + paid upgrades (website) | Free for personal use; $29/mo for teams | $29-74 |
| Drives | **Unlimited** | Unlimited | ✓ | Limited |
| Providers | **5 wizard (30+ services via S3); 56 more in rclone itself** | ~12 | ~15 | ~12 |
| Multi-account per provider | **✓** | ✗ | ✗ | ✗ |
| Safe unmount w/ upload drain | **✓ visible + bounded** | - | - | - |
| Mounts survive app restart | **✓ with full control** | ✗ | ✗ | ✗ |
| Open source | **✓ MIT** | ✗ | ✗ | ✗ |
| Test coverage | **100% line coverage, CI-gated** | ? | ? | ? |
| Offline sync | No | ✓ | ✓ | ✓ |
| Local-disk volumes | **Opt-in via FUSE** | ✗ | ✓ | ✓ |
| macOS | ✓ | ✓ | ✓ | ✓ |
| Windows | No | ✓ | ✓ | ✓ |
| Kext required | **No** | No | No | Optional |

*Honest methodology: "-" means not documented by the vendor, not
"doesn't exist." "✗" means the vendor's own documentation says the
feature is absent. Prices checked against the vendors' own pages on
2026-12-12; the other rows in November 2026.*

## Mount engines

OpenMount ships two mount engines per drive:

1. **NFS (default, kext-less)** - mounts as a network volume via
   rclone's NFS server. No kernel extensions, no root daemon, no SIP
   changes. Drives appear as `OpenMount:/` (branded server name, not
   `localhost`). macOS asks for your administrator password to create
   each drive's folder under /Volumes, and once to add the `OpenMount`
   name to /etc/hosts (declining that one falls back to `localhost`
   mounting).
2. **FUSE (opt-in)** - mounts as a local disk via FUSE-T or macFUSE.
   Requires installing a FUSE implementation.

A third engine, Apple's FSKit, is implemented in this repository but
ships only from signing forks: its entitlement is kernel-enforced and
this project never enrolls in the Apple Developer Program (see
ROADMAP.md).
   

## Finder integration

**Refresh with OpenMount** appears in Finder's right-click menu when you
browse a folder inside a mounted drive. It triggers rclone's
`vfs/refresh` for that folder, so freshly uploaded files from another
machine appear immediately without clearing the whole VFS cache.

The menu item comes from a FinderSync extension embedded in the app.
macOS requires a one-time approval, and the setting has moved around
across macOS versions:

- **macOS 13 and 14**: System Settings, Privacy & Security,
  Extensions, Added Extensions - enable OpenMount there.
- **macOS 15.2 or later**: System Settings, General, Login Items &
  Extensions, File Providers - enable OpenMount there.
- **macOS 15.0 and 15.1** shipped no settings UI for this; enable
  the extension from the Terminal instead (one time, after the first
  mount):
  `pluginkit -e use -i org.openmount.app.FinderSync`

Until approved, the menu item stays hidden and everything else works.

## Encryption

OpenMount supports rclone's client-side encryption (crypt): your
files are encrypted before they leave your Mac. Your cloud provider
stores ciphertext, not your data. Configure it manually via the
drive wizard (see [rclone crypt docs](https://rclone.org/crypt/)).

## Support OpenMount

OpenMount is free, open source, and built to be the best cloud-mount
tool on macOS. If it saves you time:

- **[♥ Sponsor on GitHub](https://github.com/sponsors/sulthonzh)** -
  $5/month keeps the CI running and the releases shipping
- **[Report an issue](https://github.com/sulthonzh/openmount/issues)** -
  bug reports and feature requests are how the product improves

## Contributing

OpenMount is community-driven. Feature requests and code
contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

Building your own product from this code? See
[FORKING.md](FORKING.md).

## Contributors

Thanks to everyone who has built OpenMount:

- **Ni Lanpeng** ([@lapendom](https://github.com/lapendom)) - the
  per-folder VFS/refresh context action (PR #15), the usage report
  that became the roadmap, and the app icon (issue #10)
- [@renovate](https://github.com/apps/renovate) - dependency updates

Contributions merge with authorship preserved - see
[CONTRIBUTING.md](CONTRIBUTING.md).

## Requirements

- macOS 13+ (Ventura or later)
- Apple Silicon or Intel (universal binary)
- rclone (installed automatically on first launch, or via brew)

## Security

- Credentials never appear on process command lines (command lines
  are world-readable via `ps`). Remote configuration and credential
  writes go through rclone's authenticated loopback RC API, and the
  rclone config lives at
  `~/Library/Application Support/OpenMount/rclone.conf` with mode 600.
- No telemetry. The only outbound traffic is rclone downloads (and
  the optional FUSE-T release lookup if you choose that engine), one
  provider identity lookup after sign-in, and rclone's own OAuth.
- Mounting prompts for your administrator password to create each
  drive's folder under /Volumes, once for the /etc/hosts alias
  (declining falls back to `localhost` mounting), and for the FUSE-T
  installer if you choose that engine.
- Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).
  The review history is in [docs/security-review.md](docs/security-review.md).

## FAQ

**Can I compare a local folder against a mounted drive to find missing
files?** Yes, with rclone itself while the drive is mounted:

```bash
rclone check /path/to/local/folder /Volumes/<drive-name> --combined -
```

This lists files that differ, are only local, or are only remote, by
size and modification time. A compare-and-backfill UI (issue #10
item 5) is on the roadmap as an optional follow-up; the command line
covers the need today.

**A provider I use is not in the wizard.** The wizard offers the five
most common providers; every other rclone backend (56+ at the
verified snapshot, more with current rclone) works by editing
`rclone.conf` directly - see
[docs/provider-support-matrix.md](docs/provider-support-matrix.md)
for the full, evidence-based list.

**Gatekeeper says the download cannot be checked.** The binary is
ad-hoc signed (this project never enrolls in the Apple Developer
Program). Allow it under System Settings, Privacy and Security, Open
Anyway - or install via Homebrew, where the cask clears the
quarantine attribute for you.

## Build from source

```bash
git clone https://github.com/sulthonzh/openmount
cd openmount
./scripts/test.sh        # full suite, 100% coverage gate
./scripts/build.sh release
make install             # installs to ~/Applications
```

## License

MIT - use it, modify it, distribute it, build a business on it.
See [LICENSE](LICENSE).
