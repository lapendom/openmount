// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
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

/// Measured host network reachability for a drive row.
enum DriveConnectivity: Equatable {
    case unknown
    case online
    case offline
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
    /// Engine actually in use for the current/last mount.
    var backend: ResolvedBackend?
    var pid: Int32?
    /// Remote-control API port for the live rclone process.
    var rcPort: Int?
    var startedAt: Date?
    /// Last known VFS disk cache usage, from rc vfs/stats.
    var cacheBytes: Int64?
    /// Uploads rclone still has to send (writeback queue), from the
    /// last vfs/stats observation: the stats poller while mounted, the
    /// unmount drain while unmounting. Nil when unknown or idle.
    var uploadsPending: Int?
    /// Non-fatal problem while mounted (e.g. a busy unmount attempt that
    /// left the drive mounted). Surfaced as a warning line, never a phase
    /// change - the volume is still live.
    /// When the current mount attempt started; drives the elapsed
    /// timer on the "Mounting ..." label so a slow recovery (up to 180 s)
    /// reads as progress, not a hang.
    var mountingSince: Date?
    /// Whole seconds elapsed since mountingSince, bumped once per second by
    /// MountManager while mounting so SwiftUI re-renders DriveStatusText.
    var mountingElapsedSeconds: Int?
    var lastError: String?
    /// Tail of the rclone log (populated on mount, adoption, stats/drain
    /// ticks, queue open, and failure).
    var logTail: [String] = []
    /// True when the mount was found already running at app launch
    /// (orphan from a previous session) and was adopted rather than started.
    var isExternal = false
    /// Last measured network state. Unknown until handleNetworkChange runs.
    var connectivity: DriveConnectivity = .unknown
}
