import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// The mount command contract: these exact argument vectors are what the
/// app spawns, verified flag-by-flag against rclone 1.68 ground truth.
/// RC credentials deliberately do NOT appear here - they ride in the
/// environment (argv is world-readable via ps).
@Suite
struct CommandBuilderTests {
    private func makeDrive(crypt: Bool = false, readOnly: Bool = false, extra: String = "") -> CloudDrive {
        var drive = CloudDrive(
            name: "Google Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: "/Volumes/Google Drive"
        )
        drive.crypt = crypt ? CryptSettings() : nil
        drive.readOnly = readOnly
        drive.extraArguments = extra
        return drive
    }

    @Test func nfsMountArgumentsDefaultVFS() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(),
            backend: .nfs,
            configPath: "/tmp/rclone.conf",
            logFile: "/tmp/logs/drive.log",
            cacheDir: "/cache"
        )
        #expect(args == [
            "--config", "/tmp/rclone.conf",
            "serve", "nfs",
            "gdrive:",
            "--addr", "127.0.0.1:0",
            "--vfs-cache-mode", "full",
            "--vfs-cache-max-size", "5G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "30m",
            "--vfs-read-chunk-size", "1M",
            "--vfs-read-chunk-size-limit", "64M",
            "--buffer-size", "2M",
            "--vfs-write-back", "5s",
            "--cache-dir", "/cache",
            "--transfers", "4",
            "--checkers", "8",
            "--rc", "--rc-addr", "127.0.0.1:0",
            "--log-file", "/tmp/logs/drive.log",
            "--log-level", "INFO",
        ])
    }

    @Test func nfsMountArgumentsWithExplicitReadAhead() {
        var drive = makeDrive()
        drive.vfs.readAheadMB = 64
        let args = RcloneService.mountArguments(
            drive: drive,
            backend: .nfs,
            configPath: "/tmp/rclone.conf",
            logFile: "/tmp/logs/drive.log",
            cacheDir: "/cache"
        )
        #expect(args.contains { $0 == "--vfs-read-ahead" })
        #expect(args.contains("64M"))
        #expect(args.contains { $0 == "--vfs-read-chunk-size-limit" })
        #expect(args.contains("2M"))
        #expect(args.contains("serve"))
        #expect(args.contains("nfs"))
        // The soft-mount options ride on OpenMount's mount_nfs call now,
        // not on the rclone serve command.
        #expect(!args.contains("-o"))
        // FUSE-only flags must NEVER ride on the serve command: the real
        // `rclone serve nfs` exits instantly on "unknown flag", while the
        // fake-binary harness accepts any argv (the fake-vs-reality gap
        // that shipped 0.3.1 broken).
        #expect(!args.contains("--noapplexattr"))
    }

    @Test func fuseMountUsesMountSubcommand() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(),
            backend: .fuse,
            configPath: "/conf",
            logFile: "/log",
        cacheDir: "/cache"
        )
        #expect(args[2] == "mount")
        #expect(args[3] == "gdrive:")
    }

    @Test func readOnlyFlag() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(readOnly: true),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log",
        cacheDir: "/cache"
        )
        #expect(args.contains("--read-only"))
    }

    @Test func cryptDrivesMountTheCryptRemote() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(crypt: true),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log",
        cacheDir: "/cache"
        )
        #expect(args[4] == "gdrive_crypt:")
    }

    @Test func cryptDriveWithStoredSectionMountsThatSection() {
        // Two encrypted drives share one account remote: each mounts its
        // own stored crypt overlay, never the other drive's.
        var drive = makeDrive(crypt: true)
        drive.cryptSectionName = "gdrive_crypt-2"
        let args = RcloneService.mountArguments(
            drive: drive,
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log",
        cacheDir: "/cache"
        )
        #expect(args[4] == "gdrive_crypt-2:")
    }

    @Test func subfolderDriveMountsTheRemotePath() {
        var drive = makeDrive()
        drive.remotePath = "Photos/2026"
        #expect(drive.mountedRemote == "gdrive:Photos/2026")
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(args[4] == "gdrive:Photos/2026")
    }

    @Test func subfolderDriveWithCryptMountsTheOverlay() {
        // The subfolder lives inside the crypt section's remote parameter;
        // the drive mounts the overlay itself, so the argv shows the
        // overlay remote only.
        var drive = makeDrive(crypt: true)
        drive.remotePath = "Photos"
        #expect(drive.mountedRemote == "gdrive_crypt:")
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(args[4] == "gdrive_crypt:")
    }

    @Test func remotePathIsSanitizedForMount() {
        var drive = makeDrive()
        drive.remotePath = "  /Photos/  "
        #expect(drive.sanitizedRemotePath == "Photos")
        #expect(drive.mountedRemote == "gdrive:Photos")

        drive.remotePath = "   "
        #expect(drive.sanitizedRemotePath == nil)
        #expect(drive.mountedRemote == "gdrive:")

        drive.remotePath = nil
        #expect(drive.mountedRemote == "gdrive:")
    }

    @Test func processSignatureDistinguishesDrivesSharingARemote() {
        // Characterization: two drives on one account remote stay
        // distinguishable through mount path + volname in the signature.
        let a = CloudDrive(name: "Drive A", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Drive A")
        var b = CloudDrive(name: "Drive B", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Drive B")
        b.crypt = CryptSettings()
        b.cryptSectionName = "gdrive_crypt-2"

        let signatureA = RcloneService.processSignature(drive: a)
        let signatureB = RcloneService.processSignature(drive: b)
        #expect(signatureA == "gdrive: /Volumes/Drive A --volname")
        #expect(signatureB == "gdrive_crypt-2: /Volumes/Drive B --volname")
        #expect(signatureA != signatureB)

        let lineB = "/usr/local/bin/rclone nfsmount gdrive_crypt-2: /Volumes/Drive B --volname Drive B --vfs-cache-mode full"
        #expect(lineB.contains(signatureB))
        #expect(!lineB.contains(signatureA))
    }

    @Test func extraArgumentsAppendedVerbatim() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(extra: "--vfs-read-chunk-streams 4"),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log",
        cacheDir: "/cache"
        )
        // Extra arguments are placed BEFORE the security-critical flags
        // so the app's binding and auth always win (last-wins).
        #expect(args.contains("--vfs-read-chunk-streams"))
        #expect(args.contains("4"))
        // Security flags are last: rc-addr must not be overridable.
        let rcAddrIndex = args.firstIndex(of: "--rc-addr")
        let extraIndex = args.firstIndex(of: "--vfs-read-chunk-streams")
        #expect(extraIndex != nil)
        #expect(rcAddrIndex != nil)
        #expect(extraIndex! < rcAddrIndex!)
    }

    @Test func unlimitedCacheOmitsFlags() {
        var drive = makeDrive()
        drive.vfs.cacheMaxSizeGB = nil
        drive.vfs.cacheMaxAgeHours = nil
        drive.vfs.readAheadMB = nil
        drive.vfs.ignoreAppleXattr = false
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(!args.contains("--vfs-cache-max-size"))
        #expect(!args.contains("--vfs-cache-max-age"))
        #expect(!args.contains("--vfs-read-ahead"))
        #expect(!args.contains("--noapplexattr"))
    }

    @Test func vfsModeMapsToRawValue() {
        var drive = makeDrive()
        drive.vfs.cacheMode = .writes
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        let index = args.firstIndex(of: "--vfs-cache-mode")!
        #expect(args[index + 1] == "writes")
    }

    @Test func processSignatureDistinguishesPrefixNamedDrives() {
        let base = CloudDrive(name: "Drive", remoteName: "drive", provider: .s3, mountPath: "/Volumes/Drive")
        let signatureBase = RcloneService.processSignature(drive: base)
        #expect(signatureBase == "drive: /Volumes/Drive --volname")

        let extended = CloudDrive(name: "Drive 2", remoteName: "drive-2", provider: .s3, mountPath: "/Volumes/Drive 2")
        let signatureExtended = RcloneService.processSignature(drive: extended)
        #expect(signatureExtended == "drive-2: /Volumes/Drive 2 --volname")

        // The shorter drive's argv line must NOT contain the extended
        // drive's signature and vice versa (prefix-name false positives).
        let baseArgvLine = "/usr/local/bin/rclone nfsmount drive: /Volumes/Drive --volname Drive --vfs-cache-mode full"
        #expect(baseArgvLine.contains(signatureBase))
        #expect(!baseArgvLine.contains(signatureExtended))
        let extendedArgvLine = "/usr/local/bin/rclone nfsmount drive-2: /Volumes/Drive 2 --volname Drive 2 --vfs-cache-mode full"
        #expect(extendedArgvLine.contains(signatureExtended))
        #expect(!extendedArgvLine.contains(signatureBase))
    }

    // MARK: re-authorization (config update argv contract)

    @Test func configUpdateArgumentsBuildTokenUpdate() {
        let args = RcloneService.configUpdateArguments(
            name: "gdrive",
            parameters: ["token": #"{"access_token":"x"}"#],
            configPath: "/conf"
        )
        #expect(args == [
            "--config", "/conf",
            "config", "update", "gdrive",
            "--non-interactive",
            "token", #"{"access_token":"x"}"#,
        ])
    }

    @Test func configUpdateArgumentsSortParametersDeterministically() {
        let args = RcloneService.configUpdateArguments(
            name: "od",
            parameters: ["drive_type": "personal", "drive_id": "b!abc", "token": "t"],
            configPath: "/conf"
        )
        #expect(args == [
            "--config", "/conf",
            "config", "update", "od",
            "--non-interactive",
            "drive_id", "b!abc",
            "drive_type", "personal",
            "token", "t",
        ])
    }
}
