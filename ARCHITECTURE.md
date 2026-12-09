# OpenMount Architecture

## Design rules

These rules keep the codebase extensible. Follow them when adding
features, engines, or services.

### Rule 1: Mount backends are a per-drive enum, argv building lives in RcloneService

```swift
// Sources/OpenMountCore/Models/MountBackend.swift - the model
enum MountBackend: String, Codable, CaseIterable, Identifiable {
    case auto, nfs, fuse
    var displayName: String { /* "NFS (kext-less)", ... */ }
    var explanation: String { /* user-facing copy per backend */ }
    var resolved: ResolvedBackend { self == .fuse ? .fuse : .nfs }
}
```

The wizard's engine picker iterates `MountBackend.allCases` and
renders `backend.displayName` / `backend.explanation`. To add an
engine: add the enum case with its metadata, add the argv branch in
`RcloneService.startMount`, and update `resolved`'s default mapping.
The picker and drive rows pick it up automatically.

### Rule 2: UI renders model metadata, not hardcoded per-engine branches

```swift
// CORRECT: the picker row reads the model
PickerOption(title: backend.displayName, value: backend)

// WRONG: per-engine branches scattered in views
if backend == .fuse { Text("Requires FUSE") }
```

`MountBackend` carries its display name and user-facing explanation;
providers carry theirs in `ProviderCatalog`. UI code never hardcodes
per-case copy.

### Rule 3: Services are injected, never constructed in views

```swift
// CORRECT: the view receives its dependencies
struct DriveRow: View {
    let mounts: MountManager  // injected
    let store: ConfigStore    // injected
}

// WRONG: the view constructs or reaches into app state
struct DriveRow: View {
    @EnvironmentObject var appModel: AppModel  // reaching
    var mounts: MountManager { appModel.mounts }  // indirection
}
```

Every view receives its dependencies through its initializer.
This makes views testable with fixture-based fakes (the existing
test harness pattern) and keeps the dependency graph explicit.

### Rule 4: Test seams are closures at the boundary

```swift
// The service accepts a closure for the side-effect boundary
struct RcloneService {
    let rcClientFactory: (Int?, RCCredentials) -> RcloneRCClient?
    // tests inject a stub; production uses the real client
}
```

Boundaries that cross process, network, or filesystem lines are
closures. Tests replace them with deterministic fakes. The current
seams: `rcClientFactory`, `onEditDrive`, `pickRefreshFolder`,
`pickKeyFile`, `pickMountDirectory`, `serverNameProvider`.
When you add a new boundary, follow the same pattern.

### Rule 5: Service surfaces are compile-enforced contracts

`Sources/OpenMountCore/Services/ServiceProtocols.swift` declares
`MountManaging`, `ConfigStoring`, `OAuthManaging`, and
`RcloneManaging` - protocol mirrors of the concrete services, adopted
via empty conformance extensions. The compiler enforces that the
mirror cannot drift from the concrete signatures.

```swift
extension MountManager: MountManaging {}
extension ConfigStore: ConfigStoring {}
```

The built-in views take the concrete types (the simplest form). The
contract is the seam for forks and third-party integrations: swap
implementations at the `AppModel` composition root, or type a custom
view generic over the protocol - the proven pattern lives in
`Tests/OpenMountTests/ProtocolAdoptionTests.swift`. See
`Sources/OpenMountCore/Services/Brand.swift` (the single-file identity).

### Rule 6: Drive configuration is per-drive, settings are per-app

```swift
// Per-drive: lives in CloudDrive (stored in config.json per drive)
drive.backend     // which engine
drive.vfs         // VFS cache settings
drive.crypt       // encryption settings
drive.readOnly    // read-only flag

// Per-app: lives in ConfigStore.settings (stored once)
settings.remountOnWake
settings.unmountAllOnQuit
settings.showCacheUsage
```

Don't mix per-drive and per-app settings. If a setting affects one
drive, it belongs in `CloudDrive`. If it affects all drives, it
belongs in `ConfigStore.settings`.

### Rule 7: Shell commands go through SystemBinaries

```swift
// CORRECT: injectable, fakeable
let outcome = try await Shell.run(binaries.diskutil, ["unmount", path])

// WRONG: hardcoded, untestable
let outcome = try await Shell.run("/usr/sbin/diskutil", ["unmount", path])
```

Every external binary goes through the `SystemBinaries` table.
Tests replace the paths with fake scripts. Never hardcode system
paths in service code.

### Rule 8: Brand.swift is the single identity source

No user-visible literal, system identifier, or product default is
hardcoded where a brand constant exists: the app name, bundle
identity, NFS server name, App Support directory, log subsystem,
rclone download URL, and the ten performance defaults all live in
`Sources/OpenMountCore/Services/Brand.swift`. See `FORKING.md` for
the fork guide.

`scripts/brand.py` parses that file at build time and stamps the app
bundle's Info.plist (name, executable, identifier), so a fork changes
one file and the whole product identity follows. `BrandTests` locks
the values (the rebrand regression surface) and verifies the parser
contract.

Adding a user-visible string that names the product? Interpolate
`Brand.appName`. Adding a tunable default? It belongs in `Brand` with
a consumer. `Brand.swift` carries the identity contract.

---

## File organization

```
Sources/OpenMountCore/
  Services/
    MountEngine.swift       ← the protocol + registry + capabilities
    NFSEngine.swift         ← the NFS engine (default)
    FUSEEngine.swift        ← the FUSE engine (opt-in)
    MountManager.swift      ← the orchestrator (engine-agnostic)
    RcloneService.swift     ← rclone command building + process lifecycle
    RCCredentialStore.swift ← RC credential persistence
    OAuthService.swift      ← OAuth account management
    NetworkMonitor.swift    ← connectivity monitoring
    Shell.swift             ← process execution with timeouts
    SystemBinaries.swift    ← the injectable binary path table
    DependencyManager.swift ← rclone installation management
    LoginItemManager.swift  ← login item management
  Models/
    MountConfig.swift       ← CloudDrive, VFSSettings, CryptSettings, MountBackend
    MountState.swift        ← DriveRuntime, MountPhase
    ProviderCatalog.swift   ← the provider list
  Persistence/
    ConfigStore.swift       ← config.json read/write
  Views/
    AddConnectionView.swift ← the drive wizard
    MenuBarView.swift       ← the popover UI
    SettingsView.swift      ← the settings panel
    OnboardingView.swift    ← first-run experience
    Components.swift        ← shared UI components
  MenuBarController.swift   ← status item management
  Utilities.swift           ← shared utilities

Sources/OpenMountFS/        ← the FSKit extension (separate target)
  OpenMountFS.swift         ← @main entry
  OpenMountFileSystem.swift ← resource probe/load/unload
  OpenMountVolume.swift     ← the passthrough volume implementation
  OMFSItem.swift            ← path-backed items

Sources/OpenMount/          ← the app entry point
  App.swift                 ← the SwiftUI App
```

## How to add a new feature

1. **A new engine?** Add a `MountBackend` case with its metadata, the argv branch in `RcloneService.startMount`, and the `resolved` mapping.
2. **A new service?** Create it, inject it via the views' initializers.
3. **A new setting?** Add to `CloudDrive` (per-drive) or `ConfigStore.settings` (per-app).
4. **A new UI panel?** Add a view file, inject the services it needs.
5. **A new shell command?** Add the binary to `SystemBinaries`, call via `Shell.run`.
6. **A new test seam?** Add a closure parameter with a production default.

Each addition is purely additive: existing code doesn't change.
