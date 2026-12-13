# Forking OpenMount

OpenMount is MIT-licensed. This guide maps how a fork works: which
customizations follow one file, where the extension points are, and
what a fork must update by hand. Engineering facts only - the license
itself is the authority on what you may do with it (short version:
keep the original copyright notice, everything else is yours).

For the design rules behind these seams see
[ARCHITECTURE.md](ARCHITECTURE.md).

## Quick start

1. Fork or copy the repository.
2. Edit `Sources/OpenMountCore/Services/Brand.swift` (identity,
   filesystem names, defaults).
3. Update the tests that lock the OpenMount identity (see
   [The fork regression tests](#the-fork-regression-tests)).
4. Run `make app` - the bundle name, executable name, and Info.plist
   identity are stamped from Brand.swift automatically.
5. Work through [The manual checklist](#the-manual-checklist)
   (icons, CI, docs).

## What follows Brand.swift automatically

Every constant in `Brand.swift` is referenced by the app and stamped
into the bundle at build time by `scripts/brand.py`:

| Constant | Surfaces where |
|---|---|
| `appName` | Menu bar, window titles, About, any user-facing text that names the product in the app (the two extensions are the exception, see below), bundle name + executable name (stamped) |
| `bundleIdentifier` | Info.plist CFBundleIdentifier (stamped) |
| `tagline`, `copyright`, `license`, `repositoryURL` | Settings > About |
| `nfsServerName` | The mount spec host (Finder's Get Info / eject dialogs) and the `/etc/hosts` alias mounts go through |
| `supportDirectoryName` | `~/Library/Application Support/<name>/` (config, logs, per-drive caches, managed rclone) |
| `logSubsystem` | os_log subsystem (Console.app), dispatch queue labels |
| `rcloneDownloadURL` | The managed-rclone installer and version check |
| `default*` / `quitDrainDeadlineSeconds` (11 tunables) | VFS cache caps, chunk/buffer sizes, NFS soft-mount timing, write-back, drain, and mount-wait deadlines - the performance feel |

The stamping contract: `make app` runs `python3 scripts/brand.py stamp`
on the built bundle's Info.plist (`CFBundleDisplayName`, `CFBundleName`,
`CFBundleExecutable`, `CFBundleIdentifier`). The source
`Packaging/Info.plist` stays a clean template, so builds never dirty
the repository. `BrandTests` verifies the parser reads exactly what
Swift sees, so the machine-readable `static let <name> = <literal>`
format cannot silently break.

**Keep the format**: string and integer constants in `Brand.swift` must
stay one-line `static let <name> = <literal>` declarations, because
`scripts/brand.py` parses them (Boolean capability constants are ignored
by `brand.py` and checked directly by `BrandTests`).

### Fork capability switches

Under `// MARK: - Fork capabilities` in `Brand.swift`, seven plain
constants control optional behaviors that forks may restrict or swap
without patching shared code or adding `#if` blocks. Every consumer
accepts an injectable parameter defaulting to `Brand.<switch>`, so the
plain test suite covers both values:

| Constant | Default | When changed |
|---|---|---|
| `promptsForAdministrator` | `true` | `false`: `PrivilegedRunner.run` refuses with `PrivilegedError.notAllowed` before invoking `osascript`; `ServerHostsAlias.ensure` falls back to `localhost`; `MountManager.ensureMountPoint` and `DependencyManager.installFuseT` refuse privileged actions before side effects. |
| `offersFuseInstaller` | `true` | `false`: `DependencyManager.installFuseT` refuses with `DependencyError.installerDisabled` before network or prompt access; Onboarding hides the FUSE-T install button; Settings > Binaries hides the Homebrew hint; Settings > About shows detect-only license copy while still detecting an installed FUSE-T. |
| `bundledRclonePath` | `"Contents/MacOS/rclone"` | Relative path inside the `.app` bundle where a bundled `rclone` binary lives when `bundlesRclone` is `true` (parsed as a string constant by `scripts/brand.py`). |
| `bundlesRclone` | `false` | `true`: `DependencyManager` resolves `rclone` only at `Brand.bundledRclonePath` inside the app bundle (skipping custom, managed, Homebrew, and `PATH` lookups), refuses Homebrew/download installs with `DependencyError.bundledBinary`, and hides install controls and the custom path section in Onboarding and Settings. |
| `offersFuseEngine` | `true` | `false`: hides FUSE from the wizard engine picker (`MountBackend.offeredCases`), resolves stored `.fuse` drives to NFS at mount time (`MountBackend.resolved`) and `.auto` in edit mode (`MountBackend.offered`), and hides FUSE sections and credits in Onboarding and Settings. Independent of `offersFuseInstaller`. |
| `unmountAllOnQuitByDefault` | `false` | `true`: defaults `AppSettings.unmountAllOnQuit` to `true` on fresh installs and configs without a saved `unmountAllOnQuit` key, and updates the Settings > General footer copy while keeping the user toggle editable. |
| `mountPointsInAppContainer` | `false` | `true`: creates `<support folder>/Volumes` (mode `0700`) on `ConfigStore` init, defaults new mount paths there, silently replaces out-of-root custom paths with the default, relocates out-of-root stored drive paths on `ConfigStore.load()` in stored order with case-insensitive deduplication, and updates the wizard footnote and edit toggle. |

Verified end-to-end: a two-line Brand.swift edit (name + bundle id)
produces a renamed, validly signed app bundle. It is not the whole
rebrand: every other constant in the table above keeps the old value
until a fork sets it, and three of them reach the user when it does
not - `supportDirectoryName` (the folder, named in the Settings
search-order note), `nfsServerName` (Finder's Get Info and the eject
dialogs) and `copyright` (About). Outside Brand.swift, `make app` embeds
the FinderSync extension, whose menu types the old name (see below).
Renaming the same two lines in a scratch checkout and running every
test group fails 8 of the 587 tests; each fails on an expectation that
still spells the old name, so each points at what to update. They are
`identityDefaults` in `BrandTests` (the brand's own values), six tests
of service-layer text that interpolates `Brand.appName` (the dependency,
login-item and mount-manager messages), and one settings test that
asserts a login-item status string. Every other view test follows the
rename by itself: its expectation reads the catalog or `Brand`.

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
- **The FinderSync extension's runtime identity and its menu copy** -
  the appex bundle ID (`org.openmount.app.FinderSync` upstream) IS
  stamped from `bundleIdentifier` by `scripts/build-findersync.sh`, but
  the distributed-notification name the extension posts and the matching
  observer constant in `MountManager` are literal strings; a fork that
  changes the bundle ID should update the notification name pair to
  stay self-consistent. The menu the extension adds to Finder is
  literal too: its title and its one item type the product name
  (`Sources/OpenMountFinderSync/FinderSyncExtension.swift`), and so do
  the appex's names (`Packaging/findersync/Info.plist`,
  `scripts/build-findersync.sh`, `Makefile`).
- **`OM_CONFIG_*` environment variables and rclone's `openmount-` style
  cache-dir prefixes** - internal plumbing, invisible to users.

## UI customization

Views live in `Sources/OpenMountCore/Views/` (wizard, menu bar
popover, settings, onboarding) and compose small pieces from
`Components.swift`. Services are injected through view initializers;
the composition root is `AppModel` in `Sources/OpenMount/App.swift` -
swap or wrap services there (see
[Swapping service implementations](#swapping-service-implementations)).

**Icon**: the app icon is the ten-PNG set in
`Packaging/AppIcon.iconset/` (the shipped one is a community
contribution from issue #10). To use your own: replace the ten PNGs,
keeping the exact file names - any 1024x1024 master downscaled to
the standard 16 through 512@2x sizes works. `make app` compiles them
into `AppIcon.icns` inside the bundle automatically (the step is
guarded: an icon-less fork still builds), and the template plist
already carries `CFBundleIconFile`. Replace the SF Symbol name in
`MenuBarController.swift` if you want
   a custom menu-bar glyph.

**Strings**: the copy typed in the view files (titles, labels,
buttons, placeholders, tooltips, alerts, status lines, menu and window
titles) lives in one file, `Sources/OpenMountCore/Views/UIStrings.swift`.
Change wording there; never type copy into a view file:
`scripts/check-ui-strings.py` fails the build on the copy it can see,
and its header lists what it cannot. An entry is a
`LocalizedStringKey` when SwiftUI renders it and a `String` when AppKit,
a scene title or one of the view helpers does; the catalog's header
states the rule. In the app target, text that names the product
interpolates `Brand.appName` (or the other constants) - grep `Brand.`
in `Sources/OpenMount` and `Sources/OpenMountCore` to find every site.
The extensions are not part of that target and do not: see the list
below and "What deliberately does NOT follow Brand.swift" above.

Not in the catalog, edited where it lives: copy the model layer owns
(provider descriptions and field labels in `ProviderCatalog.swift`,
engine names and explanations in `MountBackend.swift`, the cache-mode
and file-name-encryption names in `MountConfig.swift`, and upload-queue
event status labels in `TransferEvent.swift`); error and
progress text in the services and `Utilities.swift` (for example the
`errorDescription` strings and the install steps in
`DependencyManager.swift`); the login-item status line in
`LoginItemManager.swift`; and the extensions, which the catalog is not
compiled into: the FinderSync menu and appex names named above, and the
FSKit module's constants. Of these, only the extensions type the product
name as a literal: a fork that only changes the product name edits
`Brand.swift` and the extensions, and none of the rest of this list.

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
embedded client by default. If you want your own OAuth clients, add
`client_id`/`client_secret` fields for the provider in
`ProviderCatalog` - they are written into the remote section like any
credential - and consult rclone's backend documentation for the exact
keys your backend honors.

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
want to swap an implementation - a telemetry wrapper, a policy layer,
a different store - two patterns are proven in
`Tests/OpenMountTests/ProtocolAdoptionTests.swift`:

```swift
// 1. A view generic over the contract (renders like any view):
struct DriveRow<Mounts: MountManaging>: View {
    @ObservedObject var mounts: Mounts
    var body: some View { /* ... */ }
}

// 2. Or an existential at your composition root:
let mounts: any MountManaging = PolicyMountManager(wrapping: model.mounts)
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
  release pipeline (`.github/workflows/release.yml` documents the
  signing secrets a fork can configure for signed releases).
- **Telemetry**: there is none. The only outbound traffic is rclone
  downloads (and the optional FUSE-T release lookup), provider
  identity lookups after sign-in, and rclone's own OAuth. Remote
  configuration writes stay on the authenticated loopback RC API.
  Adding telemetry is your fork's decision (and your disclosure
  obligation).

## The fork regression tests

These tests assert OpenMount's literal identity and MUST be updated
when you fork (they are the guard against accidental identity
changes in THIS repo):

- `Tests/OpenMountTests/BrandTests.swift` - asserts every Brand
  constant's value and the brand.py parser contract.
- String assertions that spell the product name as a literal, which a
  rename fails: the eight tests described under "Verified end-to-end"
  above.
- String assertions that spell another Brand constant's value, which
  the two-line rename does not exercise: `ConfigStoreMoreTests` (App
  Support dir name) and `MountManagerTests` (hosts alias / server name).

`OnboardingViewTests`, `AddConnectionViewTests` and
`MenuBarControllerTests` are no longer listed: the experiment above fails
none of them, so their assertions follow a rename by themselves.

## The manual checklist

Beyond Brand.swift and the tests, budget an hour for:

- [ ] `Packaging/Info.plist` template defaults and
      `Packaging/entitlements.plist` (sandbox is OFF for the main app
      because it spawns rclone subprocesses and manages mounts; turn
      it on only if your distribution channel requires it).
- [ ] `.github/workflows/release.yml` - artifact names, release title,
      signing secrets, and your runner setup.
- [ ] `.github/FUNDING.yml` - remove or point to your sponsors.
- [ ] Docs: `README.md`, `CONTRIBUTING.md`, `SPONSORS.md`,
      `ROADMAP.md`, `LICENSE` header reference, `docs/releases/*`.
- [ ] Your app icon and accent color (replace the iconset PNGs, see
      above; the shipped one is a community contribution).
- [ ] The FSKit extension constants, if you ship that engine.
- [ ] The FinderSync extension's menu copy and appex names: they do not
      follow `Brand.swift` (see "What deliberately does NOT follow
      Brand.swift" and "Strings" above).
- [ ] Wording, if you want different words and not only a different
      name: `Sources/OpenMountCore/Views/UIStrings.swift` (see
      "Strings" above).

## MIT license obligations

MIT permits commercial use, modification, and rebranding. It requires
that you retain the original copyright notice and license text in
your distribution - keep `LICENSE` (or its text in your About/legal
page) with the "OpenMount contributors" line intact. Everything else -
name, icons, distribution - is yours.
