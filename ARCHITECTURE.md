# OpenMount Architecture

## Design rules

These rules keep the codebase extensible. Follow them when adding
features, engines, or services.

### Rule 1: New engines implement the `MountEngine` protocol

```swift
// Sources/OpenMountCore/Services/MyNewEngine.swift
struct MyNewEngine: MountEngine {
    let displayName = "My New Engine"
    let backend: MountBackend = .myNew  // one new enum case

    func supports(_ capability: EngineCapability) -> Bool {
        switch capability {
        case .localDisk, .kextless: return true
        default: return false
        }
    }

    func buildArguments(drive:configPath:logFile:cacheDir:) -> [String] { ... }
    func start(drive:backend:rc:logFile:rclone:onLine:) async throws -> MountSpawn { ... }
}
```

Register it in `MountEngineRegistry.engines`. The wizard, the
orchestrator, and the drive row UI pick it up automatically.
**Zero existing code changes.**

### Rule 2: Capabilities are queries, not enum comparisons

```swift
// CORRECT: the engine declares what it can do
if engine.supports(.localDisk) { showLocalDiskBadge() }

// WRONG: comparing enum cases scatters knowledge
if drive.backend == .fuse { ... }
```

The `EngineCapability` enum is the single source of truth for what
each engine supports. When you add a capability, every engine
declares whether it supports it. UI code never compares backends.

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

### Rule 5: The wizard renders engines from the registry

```swift
// The engine picker iterates registered engines, not a hardcoded list
ForEach(MountEngineRegistry.allEngines, id: \.backend) { engine in
    Toggle(engine.displayName, isOn: ...)
}
```

When you add an engine, it appears in the picker automatically.
Don't add hardcoded UI entries for specific engines.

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

1. **A new engine?** Implement `MountEngine`, register in the registry.
2. **A new service?** Create it, inject it via the views' initializers.
3. **A new setting?** Add to `CloudDrive` (per-drive) or `ConfigStore.settings` (per-app).
4. **A new UI panel?** Add a view file, inject the services it needs.
5. **A new shell command?** Add the binary to `SystemBinaries`, call via `Shell.run`.
6. **A new test seam?** Add a closure parameter with a production default.

Each addition is purely additive: existing code doesn't change.
