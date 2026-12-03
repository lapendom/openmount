import Foundation

/// Lifecycle of one drive, as shown in the menu bar.
enum MountPhase: Equatable {
    case unmounted
    case mounting
    case mounted
    case unmounting
    /// Terminal failure; payload is a user-facing message.
    case failed(String)

    var isBusy: Bool {
        self == .mounting || self == .unmounting
    }

    var isMountedLike: Bool {
        self == .mounted
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// One line of the macOS mount table (/sbin/mount output), parsed.
struct MountEntry: Equatable {
    let source: String
    let mountPoint: String
    let fileSystem: String
}

/// Ephemeral per-drive runtime state (never persisted).
struct DriveRuntime {
    var phase: MountPhase = .unmounted
    var mountProgress: MountProgress = .connecting
    var uploadStatus: UploadStatus?
    var waitingToEject = false
    var batchUploadInProgress = false
    /// Engine actually in use for the current/last mount.
    var backend: ResolvedBackend?
    var pid: Int32?
    /// Remote-control API port for the live rclone process.
    var rcPort: Int?
    var startedAt: Date?
    /// Last known VFS disk cache usage, from rc vfs/stats.
    var cacheBytes: Int64?
    /// Non-fatal problem while mounted (e.g. a busy unmount attempt that
    /// left the drive mounted). Surfaced as a warning line, never a phase
    /// change - the volume is still live.
    var lastError: String?
    /// Tail of the rclone log (populated on failure and on demand).
    var logTail: [String] = []
    /// True when the mount was found already running at app launch
    /// (orphan from a previous session) and was adopted rather than started.
    var isExternal = false
}


enum MountProgress: String, Equatable {
    case connecting = "Connecting to remote…"
    case restoringUploads = "Restoring upload queue…"
    case waitingForVolume = "Waiting for macOS to mount…"
}

struct UploadStatus: Equatable {
    let queued: Int
    let active: Int
    let errors: Int
    let outOfSpace: Bool

    var isDrained: Bool { queued == 0 && active == 0 && errors == 0 && !outOfSpace }
}
