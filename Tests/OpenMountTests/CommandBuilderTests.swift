import Testing
import Foundation

/// The mount command contract: these exact argument vectors are what the
/// app spawns, verified flag-by-flag against rclone 1.68 ground truth.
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

    private let rc = RCCredentials(user: "user123", password: "pass456")

    @Test func nfsMountArgumentsDefaultVFS() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(),
            backend: .nfs,
            configPath: "/tmp/rclone.conf",
            rc: rc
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
            "--rc-user", "user123",
            "--rc-pass", "pass456",
            "--log-level", "INFO",
        ])
    }

    @Test func fuseMountUsesMountSubcommand() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(),
            backend: .fuse,
            configPath: "/conf",
            rc: rc
        )
        #expect(args[2] == "mount")
        #expect(args[3] == "gdrive:")
    }

    @Test func readOnlyFlag() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(readOnly: true),
            backend: .nfs,
            configPath: "/conf",
            rc: rc
        )
        #expect(args.contains("--read-only"))
    }

    @Test func cryptDrivesMountTheCryptRemote() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(crypt: true),
            backend: .nfs,
            configPath: "/conf",
            rc: rc
        )
        #expect(args[3] == "gdrive_crypt:")
    }

    @Test func extraArgumentsAppendedVerbatim() {
        let args = RcloneService.mountArguments(
            drive: makeDrive(extra: "--vfs-read-chunk-streams 4"),
            backend: .nfs,
            configPath: "/conf",
            rc: rc
        )
        #expect(args.suffix(2) == ["--vfs-read-chunk-streams", "4"])
    }

    @Test func unlimitedCacheOmitsFlags() {
        var drive = makeDrive()
        drive.vfs.cacheMaxSizeGB = nil
        drive.vfs.cacheMaxAgeHours = nil
        drive.vfs.readAheadMB = nil
        drive.vfs.ignoreAppleXattr = false
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", rc: rc)
        #expect(!args.contains("--vfs-cache-max-size"))
        #expect(!args.contains("--vfs-cache-max-age"))
        #expect(!args.contains("--vfs-read-ahead"))
        #expect(!args.contains("--noapplexattr"))
    }

    @Test func vfsModeMapsToRawValue() {
        var drive = makeDrive()
        drive.vfs.cacheMode = .writes
        let args = RcloneService.mountArguments(drive: drive, backend: .nfs, configPath: "/conf", rc: rc)
        let index = args.firstIndex(of: "--vfs-cache-mode")!
        #expect(args[index + 1] == "writes")
    }
}
