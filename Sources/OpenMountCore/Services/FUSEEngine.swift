import Foundation
import os

/// The FUSE mount engine: rclone mounts the remote directly via
/// macFUSE or FUSE-T. Requires a FUSE implementation to be installed.
struct FUSEEngine: MountEngine {
    let displayName = "FUSE (FUSE-T / macFUSE)"
    let backend: MountBackend = .fuse

    func supports(_ capability: EngineCapability) -> Bool {
        switch capability {
        case .localDisk, .extendedAttributes:
            return true
        case .kextless:
            return false  // macFUSE requires a system extension
        case .networkVolume, .survivesAppRestart:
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
        args.append("mount")
        args += [drive.mountedRemote, drive.mountPath]
        args += ["--volname", drive.name]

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
        if vfs.ignoreAppleXattr {
            args.append("--noapplexattr")
        }

        args += ["--cache-dir", cacheDir]
        args += ["--transfers", "4", "--checkers", "8"]
        args += ["--rc", "--rc-addr", "127.0.0.1:0"]
        args += ["--log-file", logFile]
        args += ["--log-level", "INFO"]
        // FUSE carries the soft-mount options on the rclone command.
        args += ["-o", "soft,timeo=600,retrans=2"]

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
        // The FUSE engine delegates to RcloneService.startMount, which
        // spawns rclone mount (rclone handles the FUSE mount itself).
        try await rclone.startMount(
            drive: drive,
            backend: backend,
            rc: rc,
            logFile: logFile,
            onLine: onLine
        )
    }
}
