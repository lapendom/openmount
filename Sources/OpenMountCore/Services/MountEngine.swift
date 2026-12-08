import Foundation

/// A mount engine: a self-contained strategy for mounting a cloud
/// drive as a macOS volume. Each engine implements the full lifecycle
/// (build the rclone command, start the mount, handle teardown) behind
/// this common interface.
///
/// Engines are registered in `MountEngineRegistry` and selected by the
/// drive's `backend` configuration. Adding a new engine is purely
/// additive: implement this protocol, register it, and the wizard,
/// the orchestrator, and the UI pick it up automatically.
///
/// Design principles:
/// - Open/Closed: new engines don't modify existing code
/// - Single Responsibility: each engine owns its lifecycle
/// - Testability: engines test in isolation
protocol MountEngine: Sendable {
    /// The user-facing name (shown in the wizard and drive row).
    var displayName: String { get }

    /// The `MountBackend` case this engine handles.
    var backend: MountBackend { get }

    /// Builds the rclone command arguments for this engine.
    func buildArguments(
        drive: CloudDrive,
        configPath: String,
        logFile: String,
        cacheDir: String
    ) -> [String]

    /// Starts the mount: spawns rclone, waits for readiness, and
    /// performs any engine-specific mount step (e.g., mount_nfs for NFS).
    /// Returns the process handle + log tail.
    func start(
        drive: CloudDrive,
        backend: ResolvedBackend,
        rc: RCCredentials,
        logFile: URL,
        rclone: RcloneService,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> MountSpawn

    /// True when this engine supports a specific capability.
    /// The UI reads this to show/hide features per-engine.
    func supports(_ capability: EngineCapability) -> Bool
}

/// Capabilities that vary by engine. The UI and orchestrator check
/// these instead of comparing backend enums — new engines declare
/// their capabilities, and existing code adapts automatically.
enum EngineCapability: Sendable, Hashable {
    /// The engine mounts as a network volume (NFS-style).
    case networkVolume
    /// The engine mounts as a local disk (FUSE/FSKit-style).
    case localDisk
    /// The engine survives the app quitting (the rclone process
    /// stays alive and is re-adopted on relaunch).
    case survivesAppRestart
    /// The engine requires no kernel extension or system extension.
    case kextless
    /// The engine supports per-file xattr operations.
    case extendedAttributes
}

/// Registry: maps backend cases to engine implementations.
/// New engines register here; everything else discovers them through
/// this single point.
enum MountEngineRegistry {
    private static let engines: [MountBackend: MountEngine] = [
        .nfs: NFSEngine(),
        .fuse: FUSEEngine(),
    ]

    /// The engine for a backend case (nil = unsupported on this system).
    static func engine(for backend: MountBackend) -> MountEngine? {
        engines[backend]
    }

    /// All registered engines (for the wizard's picker).
    static var allEngines: [MountEngine] {
        engines.values.sorted { $0.displayName < $1.displayName }
    }

    /// Resolves a drive's backend to an engine (handles `.auto`).
    static func resolve(for drive: CloudDrive) -> MountEngine? {
        // ResolvedBackend is the non-auto form; map it back to the
        // MountBackend case the registry keys on.
        let resolved = drive.backend.resolved
        let key: MountBackend = resolved == .fuse ? .fuse : .nfs
        return engine(for: key)
    }
}
