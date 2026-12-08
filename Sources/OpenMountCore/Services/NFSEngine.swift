import Foundation
import os

/// The NFS mount engine: rclone serves the remote and OpenMount
/// performs the mount via `mount_nfs` with a branded server spec.
/// Kext-less, root-less, and the default engine for all drives.
struct NFSEngine: MountEngine {
    let displayName = "NFS (kext-less)"
    let backend: MountBackend = .nfs

    func supports(_ capability: EngineCapability) -> Bool {
        switch capability {
        case .networkVolume, .survivesAppRestart, .kextless:
            return true
        case .localDisk, .extendedAttributes:
            return false
        }
    }

    func buildArguments(
        drive: CloudDrive,
        configPath: String,
        logFile: String,
        cacheDir: String
    ) -> [String] {
        var args = ["--config", configPath]
        // NFS: rclone SERVES the remote and OpenMount performs the
        // mount itself. The mount options (-o soft,timeo,...) ride on
        // OpenMount's own mount_nfs invocation in start().
        args += ["serve", "nfs", drive.mountedRemote]
        args += ["--addr", "127.0.0.1:0"]

        if drive.readOnly {
            args.append("--read-only")
        }

        let vfs = drive.vfs
        args += ["--vfs-cache-mode", vfs.cacheMode.rawValue]
        if let gb = vfs.cacheMaxSizeGB {
            args += ["--vfs-cache-max-size", "\(gb)G"]
        }
        if let hours = vfs.cacheMaxAgeHours {
            args += ["--vfs-cache-max-age", "\(hours)h"]
        }
        args += ["--dir-cache-time", "\(vfs.dirCacheTimeMinutes)m"]
        args += ["--vfs-read-chunk-size", "\(vfs.readChunkSizeMB)M"]
        args += ["--vfs-read-chunk-size-limit", "64M"]
        args += ["--buffer-size", "2M"]
        if let ahead = vfs.readAheadMB {
            args += ["--vfs-read-ahead", "\(ahead)M"]
        }
        args += ["--vfs-write-back", "\(vfs.writeBackSeconds)s"]

        // NOTE: the NFS soft-mount options (patient timeo/retrans) are
        // NOT rclone flags — they ride on OpenMount's mount_nfs call.

        args += ["--cache-dir", cacheDir]
        args += ["--transfers", "4", "--checkers", "8"]
        args += ["--rc", "--rc-addr", "127.0.0.1:0"]
        args += ["--log-file", logFile]
        args += ["--log-level", "INFO"]

        let extra = drive.extraArguments.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if !extra.isEmpty {
            args += extra.map(String.init)
        }
        return args
    }

    func start(
        drive: CloudDrive,
        backend: ResolvedBackend,
        rc: RCCredentials,
        logFile: URL,
        rclone: RcloneService,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> MountSpawn {
        // The NFS engine delegates to RcloneService.startMount, which
        // handles: spawn serve nfs → wait for the NFS port notice →
        // mount_nfs with the branded spec.
        try await rclone.startMount(
            drive: drive,
            backend: backend,
            rc: rc,
            logFile: logFile,
            onLine: onLine
        )
    }
}
