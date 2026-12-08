# The QuadByte / OpenMount Pro Fork

**Status**: Planning (this document is the blueprint)
**Prerequisite**: Apple Developer Program enrollment ($99/year, Individual first)
**Repo**: `github.com/quadbyte/openmount` (private, created when Pro is built)

## What this fork IS

The Pro fork is **the same codebase** as `sulthonzh/openmount` with
three additions:

1. The **signed FSKit appex** (the entitlement that makes drives
   appear as local disks)
2. The **offline sync engine** (smart-sync: files available offline,
   edits uploaded on reconnect)
3. The **encryption wizard** (one-click rclone crypt setup)

Plus the Apple-integrated packaging:
- Notarized builds (no Gatekeeper warnings)
- Mac App Store distribution ($14.99, one-time)
- Auto-updates via the App Store

## What this fork is NOT

- It is NOT a different product. The free version IS the product.
- It is NOT feature-gated. The free version has no limits.
- It is NOT a fork in the "divergent codebase" sense. It is the
  same code, built with different signing and two additional modules.

## The build pipeline

```
sulthonzh/openmount (public, MIT)          quadbyte/openmount-pro (private)
    │                                              │
    │  git clone / submodule                       │
    ▼                                              ▼
┌─────────────────────────────────────────────────────────┐
│                  Pro Build Pipeline                      │
│                                                          │
│  1. Clone sulthonzh/openmount (the OSS code)            │
│  2. Copy the private modules:                            │
│     - LicenseManager.swift                              │
│     - OfflineSyncEngine.swift                           │
│     - EncryptionWizard.swift                            │
│  3. Build the FSKit appex:                              │
│     - Sources/OpenMountFS/ (from OSS repo)              │
│     - Sign with Developer ID + fskit entitlement        │
│  4. Build the app bundle:                               │
│     - Sources/OpenMountCore/ (from OSS repo)            │
│     - Sources/OpenMount/ (from OSS repo)               │
│     - The private modules                              │
│     - Sign with Developer ID                            │
│  5. Notarize with notarytool                            │
│  6. Package the .zip + .sha256                          │
│  7. Publish to the App Store + direct download          │
└─────────────────────────────────────────────────────────┘
```

## The private modules (what lives in quadbyte/openmount-pro)

```
quadbyte/openmount-pro/
  ├── Sources/
  │     LicenseManager.swift
  │     │     // App Store receipt check + direct license key
  │     │     // verification (offline, public-key signed)
  │     │     // No feature gating for the free tier — the free
  │     │     // tier has no limits. This ONLY gates the Pro-
  │     │     // specific features: FSKit, offline, encryption.
  │     │
  │     OfflineSyncEngine.swift
  │     │     // Marks folders as "keep offline"
  │     │     // Monitors connectivity (NWPathMonitor)
  │     │     // Queues edits, uploads on reconnect
  │     │     // UI: per-drive "Available offline" toggle
  │     │
  │     EncryptionWizard.swift
  │     │     // 3-step wizard: pick drive → set password → done
  │     │     // Wraps rclone crypt setup in SwiftUI
  │     │     // No terminal required
  │     │
  │     └── Views/
  │           ProUpgradeView.swift
  │           │     // "OpenMount is free. Pro adds offline,
  │           │     // local disks, and encryption. $14.99."
  │           │
  │           OfflineSyncSettings.swift
  │           EncryptionWizardView.swift
  │
  ├── scripts/
  │     build-pro.sh
  │     │     // The pipeline described above
  │     │
  │     generate-license-key.swift
  │     │     // YOUR tool (never shipped) — generates the
  │     │     // signed license keys for direct sales
  │
  ├── Packaging/
  │     pro-entitlements.plist
  │     │     // The fskit entitlement + notarization
  │     │     // Same as OSS version + Developer ID profile
  │
  └── README.md
        // Internal: how to build, sign, and distribute
```

## The App Store listing

```
Title:        OpenMount
Subtitle:     Mount Google Drive, S3, OneDrive as local disks
Price:        $14.99 (one-time)
Category:     Developer Tools / Utilities

Description:
  OpenMount mounts Google Drive, OneDrive, Dropbox, S3, SFTP,
  and 70+ cloud services as drives on your Mac — with an
  operations layer that actually manages them.

  This App Store version includes:
  • Offline sync — your files available without internet,
    edits sync when reconnected
  • Local-disk mounting — drives appear as real disks, not
    network volumes (works with Final Cut, Logic, and other
    professional apps)
  • One-click encryption — client-side encryption without
    the terminal
  • Notarized + auto-updated via the App Store

  The free version (github.com/sulthonzh/openmount) has all
  mounting features, unlimited drives, and is open source.
  This version adds the professional features.

  455 tests. 100% line coverage. Open source core.
```

## The pricing

| Tier | Price | Channel | What you get |
|---|---|---|---|
| Free | $0 | GitHub, brew | Everything: unlimited drives, all mounting, all reliability |
| App Store | $14.99 | Mac App Store | Free + offline sync, FSKit local-disk, encryption wizard, notarized, auto-update |
| Direct | $19 | quadbyte.com | Same as App Store, via license key |
| Teams | $49/seat/year | Direct (B2B) | Same + central config, shared keys, audit logging, priority support |

## The revenue model

```
Apple Developer Program:  $99/year (the cost)
Break-even:               7 App Store sales ($14.99 × 7 = $105)
100 sales:               $1,499 (profit: $1,400)
1,000 sales:             $14,990 (profit: $14,891)

Plus:
  GitHub Sponsors:        $5-20/month per sponsor
  Setup sessions:         $150/hour
  Teams tier:             $49/seat/year (B2B)
  Studio (the real goal): $10/month per user
```

## The QuadByte org structure (when it exists)

```
github.com/quadbyte
  ├── .github                    ← org profile README
  │     └── profile/README.md   ← "We build reliable software"
  │
  ├── openmount                  ← public (if we mirror; or keep at sulthonzh)
  │     (see the decision below)
  │
  ├── openmount-pro              ← private (the Pro build modules)
  │     (the repo described above)
  │
  ├── studio                     ← the future revenue engine
  │
  └── workspace                  ← org-level workspace docs
```

**The repo location decision**: keep the OSS repo at
`sulthonzh/openmount` (personal, better for community trust) and
the Pro build at `quadbyte/openmount-pro` (private, company-owned).
This is the HashiCorp model: the OSS tool is personal/community,
the commercial product is company.

## Migration path (Individual → Organization)

When QuadByte becomes a registered PT:
1. Contact Apple Developer Support
2. Request migration from Individual to Organization
3. Provide the D-U-N-S number and business documents
4. Apple converts the membership (same $99/year)
5. App Store listings update to "QuadByte"
6. GitHub org (`quadbyte`) becomes the distribution identity

Until then: everything runs under `sulthonzh` with the Individual
account. The migration is a name change, not a structural change.
