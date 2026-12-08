# Pro Fork Architecture & Platform Strategy

Date: 2026-12-09
Status: Planning (pre-implementation)

## The fork strategy

```
github.com/sulthonzh/openmount (OSS, public)
    │
    │  Same codebase, full history, all tests
    │
    ├── Sources/OpenMountCore/       ← OSS: everything free
    │     Services/MountManager.swift    engine orchestrator
    │     Services/RcloneService.swift   rclone command builder
    │     Services/RCCredentialStore.swift
    │     Models/MountConfig.swift       drive config + engine choice
    │     Views/AddConnectionView.swift  the wizard
    │     Views/MenuBarView.swift        the popover UI
    │     Views/SettingsView.swift
    │
    ├── Sources/OpenMountFS/           ← OSS: FSKit extension code
    │     OpenMountFS.swift               @main entry
    │     OpenMountFileSystem.swift      probe/load/unload
    │     OpenMountVolume.swift           full passthrough volume
    │     OMFSItem.swift                  path-backed items
    │
    ├── Tests/OpenMountTests/          ← OSS: all 455 tests
    │
    └── scripts/                       ← OSS: all build/test scripts

PRIVATE (when Pro is built, NOT in this repo):

    Pro additions (in a private repo or a private directory):
    ├── LicenseManager.swift           the $19 unlock
    ├── OfflineSyncEngine.swift        the smart-sync feature
    ├── EncryptionWizard.swift         one-click rclone crypt
    ├── ProUpgradeView.swift           the "upgrade" UI
    └── The App Store build pipeline   signed + notarized + FSKit-enabled
```

## Why this structure works for the fork

1. **The engine code is already engine-agnostic.** MountManager
   orchestrates; RcloneService builds commands per backend; the
   backend is a per-drive config (`drive.backend`). Adding the FSKit
   engine is additive: a new case in the enum, a new code path in
   mountArguments/startMount, a new entry in the wizard's picker.

2. **The FSKit extension is already separated.** `Sources/OpenMountFS/`
   is its own target with its own build script. The code is public and
   auditable; the entitlement is gated on Apple enrollment (the
   enrollment enables the SIGNED build, not the code).

3. **The Pro features are additive, not structural.** Offline sync,
   encryption wizard, unlimited drives, and the FSKit engine activation
   are all NEW files that sit ON TOP of the existing architecture:
   - LicenseManager: reads App Store receipt or license key → `isPro`
   - Drive limit: `store.drives.count < maxDrives` (one line)
   - Offline sync: a new service + a toggle in Settings
   - FSKit activation: `if LicenseManager.shared.isPro && backend == .fskit`
   None of these MODIFY existing code; they GATE access to it.

4. **The private repo builds on the public repo.** The Pro build is:
   ```
   git clone https://github.com/sulthonzh/openmount
   git submodule add https://github.com/sulthonzh/openmount-pro
   # Build: the OSS code + the Pro overlay
   # Sign with Developer ID + the FSKit entitlement
   # Distribute via App Store + direct
   ```
   The public repo never contains the license check or the Pro UI.
   The private repo contains only the additions.

## The engine abstraction (current state, already sufficient)

The current code has 5 branch points on the backend:

| File | What it branches on |
|---|---|
| `RcloneService.mountArguments()` | NFS gets `serve nfs` + `--addr`; FUSE gets `mount` + `--volname` |
| `RcloneService.startMount()` | NFS runs mount_nfs; FUSE doesn't |
| `RcloneService.swift:421` | the `--noapplexattr` FUSE-only flag |
| `MountManager.swift:575` | the reconcile path |
| `Components.swift:47` | the UI engine picker |

**This is sufficient for the Pro fork.** The branch points are clean,
well-tested, and each engine is self-contained. A formal
`MountEngineProtocol` refactor is nice-to-have but NOT required —
it would be 200 lines of refactoring with zero user-visible change.

**When to refactor**: if we add a fourth engine (WebDAV, SMB, direct
rclone serve without NFS), extract the protocol then. Three engines
with 5 branch points is fine.

## Platform strategy: macOS only

| Platform | Support? | Reasoning |
|---|---|---|
| **macOS** | ✓ (current) | The product. Highest willingness to pay, highest quality bar, rclone works perfectly, the menu bar paradigm is native |
| **Windows** | ✗ (12+ months) | Complete rewrite (different language, different UI, different mount system). Competitors who went cross-platform got worse on both. rclone works on Windows via CLI/Winfsp — the audience exists but the effort is 3-6 months |
| **Linux** | ✗ | Smallest market, lowest willingness to pay, rclone already works via CLI/FUSE. The value proposition is weakest here |
| **Android** | ✗ | Different paradigm entirely (no mount filesystem, different storage model). Would be a new product, not a port |

**The website should say:**
> "OpenMount is macOS only, on purpose. Every feature is designed
> for the Mac: the menu bar app, the Finder integration, the NFS
> engine, the local-disk FSKit engine. We'd rather be the best
> cloud-mount tool on one platform than mediocre on four."

This is a POSITIONING choice, not a limitation. It filters for users
 who value quality over cross-platform convenience.

## The website structure

```
openmount.quadbyte.com (or openmount.dev)

/                    Landing page
                     ├── Hero: "Your cloud drives. On your Mac. Reliable."
                     ├── The 30-second pitch
                     ├── Download (brew / GitHub / App Store)
                     └── 3 screenshots (menu bar, Finder, settings)

/compare             The detailed comparison (the 12-competitor table)
                     ├── Interactive table (sortable, filterable)
                     ├── "Why we built this" (the storm fix story)
                     └── Honest footnotes (the ✗/—/✓ methodology)

/features            Feature pages
                     ├── The reliability story (safe unmount, no zombies)
                     ├── The engine explanation (NFS vs FUSE vs FSKit)
                     └── The rclone advantage (70+ providers)

/download            Installation
                     ├── brew install (copy-paste command)
                     ├── Direct download (.zip)
                     ├── App Store (when enrolled)
                     └── Build from source (for developers)

/pro (when ready)    The Pro tier
                     ├── What Pro adds (unlimited, offline, FSKit)
                     ├── Buy ($19 once or $14.99 App Store)
                     └── FAQ (licensing, refunds)

/blog                Engineering stories
                     ├── The 232,000 timeout storm
                     ├── Why 455 tests
                     └── How FSKit works
```

## What to do RIGHT NOW (this week)

| # | Task | Effort | Why |
|---|---|---|---|
| 1 | Add the comparison table to the README | 30 min | Marketing: the data is ready |
| 2 | Add the FUNDING.yml (GitHub Sponsors) | 5 min | Revenue: the sponsor button |
| 3 | Add the "Support / Book a session" README section | 15 min | Revenue: consulting path |
| 4 | Register the domain (openmount.dev or similar) | 10 min + $12/yr | The website home |
| 5 | Write the "Show HN" post | 1 hour | Distribution: the launch |
| 6 | Post to r/macapps, r/selfhosted, rclone forum | 30 min | Distribution: the audience |
| 7 | The engine architecture doc (this file) | done ✓ | Strategy: the reference |

**NOT now (wait for revenue/enrollment):**
- The Pro fork (wait until 3-drive limit is actually hit by real users)
- The App Store listing (wait for the $99 enrollment)
- The website (wait for the domain + the audience from the launch post)
- Cross-platform (wait for 12 months of macOS traction first)


## Final decisions (2026-12-09 conversation)

1. **No separate naming**: both versions are "OpenMount". The App
   Store version is just "OpenMount" at $14.99. No "Pro" suffix.
2. **No drive limits in the free version**: the free tier is
   unlimited. The paid tier adds offline sync, FSKit, encryption,
   notarization, and App Store distribution.
3. **The Pro tier has 3 features (not 1)**:
   - Offline sync (Mountain Duck charges $49 for this alone)
   - FSKit local-disk engine (unique: no competitor has this)
   - Encryption wizard (CloudMounter markets this as their headline)
4. **Contributors get Pro for free**: 3+ merged PRs = App Store
   promo code.
5. **macOS only**: no Windows, no Linux, no Android. This is a
   positioning choice, not a limitation.
6. **Personal Apple Developer first** ($99 Individual, migrate to
   Organization when the PT exists).
7. **GitHub Sponsors on the personal account** (sulthonzh), not
   the org. The company sells things; the person accepts donations.
8. **MIT license** (already in place) — same as rclone, VS Code.
9. **Same name, same icon, same brand**: the App Store version IS
   the Pro version. There is no "OpenMount Pro" as a separate
   identity.
