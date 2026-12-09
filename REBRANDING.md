# Forking OpenMount: the rebrand + commercial guide

OpenMount is MIT-licensed and structured so a company can rebrand it
and ship a commercial product without forking the codebase structure
apart. This guide is the complete map: what follows one file, what
needs a checklist, and where the extension points are.

For the engineering rules behind these decisions see
[ARCHITECTURE.md](ARCHITECTURE.md). For license obligations (short
version: keep the original copyright notice) see the end of this file.

## Quick start

1. Fork or copy the repository.
2. Edit `Sources/OpenMountCore/Services/Brand.swift` (identity,
   filesystem names, defaults).
3. Update the tests that lock the OpenMount identity (see
   [The rebrand regression tests](#the-rebrand-regression-tests)).
4. Run `make app` - the bundle name, executable name, and Info.plist
   identity are stamped from Brand.swift automatically.
5. Work through [The manual checklist](#the-manual-checklist)
   (icons, CI, docs, distribution).

## What follows Brand.swift automatically

Every constant in `Brand.swift` is referenced by the app and stamped
into the bundle at build time by `scripts/brand.py`:

| Constant | Surfaces where |
|---|---|
| `appName` | Menu bar, window titles, About, all user-facing text, bundle name + executable name (stamped), App Support paths in UI copy |
| `bundleIdentifier` | Info.plist CFBundleIdentifier (stamped) |
| `tagline`, `copyright`, `license`, `repositoryURL` | Settings > About |
| `nfsServerName` | The mount spec host (Finder's Get Info / eject dialogs) and the `/etc/hosts` alias mounts go through |
| `supportDirectoryName` | `~/Library/Application Support/<name>/` (config, logs, per-drive caches, managed rclone) |
| `logSubsystem` | os_log subsystem (Console.app), dispatch queue labels |
| `rcloneDownloadURL` | The managed-rclone installer and version check |
| `default*` (10 tunables) | VFS cache caps, chunk/buffer sizes, NFS soft-mount timing, write-back and drain deadlines - the product's performance feel |

The stamping contract: `make app` runs `python3 scripts/brand.py stamp`
on the built bundle's Info.plist (`CFBundleDisplayName`, `CFBundleName`,
`CFBundleExecutable`, `CFBundleIdentifier`). The source
`Packaging/Info.plist` stays a clean template, so builds never dirty
the repository. `BrandTests` verifies the parser reads exactly what
Swift sees, so the machine-readable `static let <name> = <literal>`
format cannot silently break.

**Keep the format**: string constants in `Brand.swift` must stay
one-line `static let <name> = "<value>"` declarations, because
`scripts/brand.py` parses them.

## What deliberately does NOT follow Brand.swift

- **The Swift module name (`OpenMount`), type names, and the build
  artifact name (`build/release/OpenMount`). They are internal identifiers;
  renaming them cascades through ~35 test files' imports and the build
  scripts for zero user-visible gain. The bundle executable IS branded -
  the Makefile copies the artifact to `$(APP_NAME)` and stamps
  `CFBundleExecutable` to match. Rename only if you have a reason.
- **The FSKit extension** (`Sources/OpenMountFS/`, `scripts/build-fskit.sh`,
  `Packaging/fskit/Info.plist`). It is an experimental, separately
  compiled module with its own constants (`openmount.fs`, personality
  names, container UUID). If you ship it, update its constants by hand.
- **`OM_CONFIG_*` environment variables and rclone's `openmount-` style
  cache-dir prefixes** - internal plumbing, invisible to users.

## UI customization

Views live in `Sources/OpenMountCore/Views/` (wizard, menu bar
popover, settings, onboarding) and compose small pieces from
`Components.swift`. Services are injected through view initializers;
the composition root is `AppModel` in `Sources/OpenMount/App.swift` -
swap or wrap services there (see
[Swapping service implementations](#swapping-service-implementations)).

**Icon** (none ships today; the menu bar icon is the SF Symbol
`externaldrive`):

1. Create `Packaging/Assets.xcassets/AppIcon.appiconset` with your icon
   (1024x1024 PNG plus the standard sizes) and, if you want a custom
   accent, `AccentColor.colorset`.
2. Compile the catalog into the bundle during `make app`:

   ```bash
   xcrun actool Packaging/Assets.xcassets \
       --compile MyApp.app/Contents/Resources \
       --platform macosx --minimum-deployment-target 13.0 \
       --app-icon AppIcon
   ```

3. Set `CFBundleIconFile = AppIcon` in the stamped Info.plist (add it
   to `scripts/brand.py`'s `STAMP_KEYS` or to the template plist).
4. Replace the SF Symbol name in `MenuBarController.swift` if you want
   a custom menu-bar glyph.

**Strings**: all user-visible text interpolates `Brand.appName` (or
the other constants) - grep `Brand.` in `Sources/` to find every site.
Adding copy is normal SwiftUI work; nothing is code-generated.

## Adding or removing providers

The wizard renders `ProviderKind.allCases` from
`Sources/OpenMountCore/Models/ProviderCatalog.swift`. To add a
provider: add the enum case, its `displayName`, SF Symbol, rclone type,
auth kind, marketing blurb, and (for credential-based providers) its
`ProviderField` list. The wizard, the account-grouping UI, and
`ConfigStore.existingAccounts` pick it up automatically. Removing a
case removes it from the wizard (stored drives using it still mount -
rclone owns the protocol layer).

OAuth sign-in delegates to `rclone authorize` and uses rclone's
embedded client by default. If you want your own OAuth clients (your
brand on the consent screen), add `client_id`/`client_secret` fields
for the provider in `ProviderCatalog` - they are written into the
remote section like any credential - and consult rclone's backend
documentation for the exact keys your backend honors.

## Tuning the product feel

All performance defaults are the `default*` constants in `Brand.swift`
(cache caps, read chunk size, buffer size, NFS soft-mount timing,
write-back, drain deadlines). User-visible defaults copy (like the
Settings footnote) interpolates them, so the two cannot drift.

Per-drive overrides live in `CloudDrive.vfs` (see
`ARCHITECTURE.md` rule 6); per-app toggles in `AppSettings`.

## Swapping service implementations

The service contracts in
`Sources/OpenMountCore/Services/ServiceProtocols.swift`
(`MountManaging`, `ConfigStoring`, `OAuthManaging`, `RcloneManaging`)
mirror the concrete services exactly, and the conformances at the
bottom of that file are compile-enforced - the contract cannot drift
from reality.

The built-in views take the concrete types (simplest form). When you
want to swap an implementation - a telemetry wrapper, an enterprise
policy layer, a different store - two patterns are proven in
`Tests/OpenMountTests/ProtocolAdoptionTests.swift`:

```swift
// 1. A view generic over the contract (renders like any view):
struct DriveRow<Mounts: MountManaging>: View {
    @ObservedObject var mounts: Mounts
    var body: some View { /* ... */ }
}

// 2. Or an existential at your composition root:
let mounts: any MountManaging = TelemetryMountManager(wrapping: model.mounts)
```

Then wire the swapped instance through `AppModel`. Because every
requirement matches what the views already call, no view changes are
needed beyond the property type.

## Integrations

- **rclone discovery order** (user-set path, managed binary,
  Homebrew, system PATH) lives in `DependencyManager` +
  `SystemBinaries.swift` - both injectable, both covered by fake
  binary tests.
- **The rclone download server** is `Brand.rcloneDownloadURL`.
- **Update channel**: there is no in-app self-update; distribution is
  Homebrew cask + GitHub Releases. A fork sets up its own tap and
  release pipeline (`.github/workflows/release.yml` needs your Apple
  developer-ID signing certificate and App Store Connect API key as
  repository secrets - see the workflow file for the exact variable
  names).
- **Telemetry**: there is none. The only outbound traffic is rclone
  downloads, provider identity lookups after sign-in, and rclone's own
  OAuth. Keeping it that way is a feature; adding telemetry is your
  fork's decision (and your disclosure obligation).

## The rebrand regression tests

These tests assert OpenMount's literal identity and MUST be updated
when you rebrand (they are the guard against accidental identity
changes in THIS repo):

- `Tests/OpenMountTests/BrandTests.swift` - asserts every Brand
  constant's value and the brand.py parser contract.
- String assertions that render Brand-interpolated copy:
  `SettingsViewTests`, `OnboardingViewTests`,
  `AddConnectionViewTests`, `MenuBarControllerTests`,
  `LoginItemManagerTests`, `ConfigStoreMoreTests` (App Support dir
  name), `MountManagerTests` (hosts alias / server name),
  `DependencyManagerMoreTests` (download host).

## The manual checklist

Beyond Brand.swift and the tests, budget an hour for:

- [ ] `Packaging/Info.plist` template defaults and
      `Packaging/entitlements.plist` (sandbox is OFF for the main app;
      App Store distribution requires turning it on).
- [ ] `.github/workflows/release.yml` - artifact names, release title,
      signing secrets, and your runner setup.
- [ ] `.github/FUNDING.yml` - remove or point to your sponsors.
- [ ] Docs: `README.md`, `CONTRIBUTING.md`, `SPONSORS.md`,
      `ROADMAP.md`, `LICENSE` header reference, `docs/releases/*`.
- [ ] App icon + accent color (see above) - none exists today.
- [ ] The FSKit extension constants, if you ship that engine.
- [ ] Distribution decisions: direct download, Homebrew tap, App
      Store (the Pro-fork path - FSKit and notarization require an
      Apple Developer Program enrollment).

## MIT license obligations

MIT permits commercial use, modification, and rebranding. It requires
that you retain the original copyright notice and license text in
your distribution - keep `LICENSE` (or its text in your About/legal
page) with the "OpenMount contributors" line intact. Everything else -
name, icons, pricing, distribution - is yours.

Nothing here is legal advice; if your product gets serious, get real
counsel.
