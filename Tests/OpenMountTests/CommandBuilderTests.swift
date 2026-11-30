import Testing
import Foundation
#if canImport(OpenMountCore)
@testable import OpenMountCore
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
            logFile: "/tmp/logs/drive.log"
        )
        #expect(args == [
            "--config", "/tmp/rclone.conf",
            "nfsmount",
            "gdrive:",
            "/Volumes/Google Drive",
            "--volname", "Google Drive",
            "--vfs-cache-mode", "full",
            "--vfs-cache-max-size", "5G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "30m",
            "--vfs-read-chunk-size", "32M",
            "--vfs-read-ahead", "256M",
            "--vfs-write-back", "5s",
            "--noapplexattr",
            "--transfers", "4",
            "--checkers", "8",
            "--rc", "--rc-addr", "127.0.0.1:0",
            "--log-file", "/tmp/logs/drive.log",
            "--log-level", "INFO",
        ])
    }

    @Test func fuseMountUsesMountSubcommand() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(),
            backend: .fuse,
            configPath: "/conf",
            logFile: "/log"
        )
        #expect(args[2] == "mount")
        #expect(args[3] == "gdrive:")
    }

    @Test func readOnlyFlag() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(readOnly: true),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log"
        )
        #expect(args.contains("--read-only"))
    }

    @Test func cryptDrivesMountTheCryptRemote() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(crypt: true),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log"
        )
        #expect(args[3] == "gdrive_crypt:")
    }

    @Test func extraArgumentsAppendedVerbatim() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(extra: "--vfs-read-chunk-streams 4"),
            backend: .nfs,
            configPath: "/conf",
            logFile: "/log"
        )
        #expect(args.suffix(2) == ["--vfs-read-chunk-streams", "4"])
    }

    @Test func unlimitedCacheOmitsFlags() {
        var drive = makeDrive()
        drive.vfs.cacheMaxSizeGB = nil
        drive.vfs.cacheMaxAgeHours = nil
        drive.vfs.readAheadMB = nil
        drive.vfs.ignoreAppleXattr = false
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log")
        #expect(!args.contains("--vfs-cache-max-size"))
        #expect(!args.contains("--vfs-cache-max-age"))
        #expect(!args.contains("--vfs-read-ahead"))
        #expect(!args.contains("--noapplexattr"))
    }

    @Test func vfsModeMapsToRawValue() {
        var drive = makeDrive()
        drive.vfs.cacheMode = .writes
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", logFile: "/log")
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
}
