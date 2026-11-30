import Testing
import Foundation
#if canImport(OpenMountCore)
@testable import OpenMountCore
#endif

/// Parsers validated against captured output of real rclone 1.68.2 runs
/// and real /sbin/mount output.
@Suite
struct ParsingTests {
    // MARK: RC port

    @Test func parseRCPortFromRealLogLine() {
        let line = "2026/11/29 20:18:51 NOTICE: Serving remote control on http://127.0.0.1:64702/"
        #expect(RcloneService.parseRCPort(line: line) == 64702)
    }

    @Test func parseRCPortIgnoresUnrelatedLines() {
        #expect(RcloneService.parseRCPort(line: "2026/11/29 20:18:51 NOTICE: NFS Server running at 127.0.0.1:64703") == nil)
        #expect(RcloneService.parseRCPort(line: "random log noise") == nil)
    }

    // MARK: NFS port

    @Test func parseNFSPortFromRealLogLine() {
        let line = "2026/11/29 20:16:04 NOTICE: NFS Server running at 127.0.0.1:64175"
        #expect(RcloneService.parseNFSPort(line: line) == 64175)
    }

    @Test func parseNFSPortIgnoresUnrelatedLines() {
        #expect(RcloneService.parseNFSPort(line: "NOTICE: Serving remote control on http://127.0.0.1:64702/") == nil)
    }

    // MARK: authorize token

    @Test func parseAuthorizeTokenFromDocumentedFormat() {
        let output = """
        NOTICE: Make sure your Redirect URL is set to "http://localhost:53682/" in your custom config.
        NOTICE: Log in and authorize rclone for access
        NOTICE: Waiting for code...
        Got code
        Paste the following into your remote machine --->
        {"access_token":"ya29.a0ARrdaM-abc","token_type":"Bearer","refresh_token":"1//09xyz","expiry":"2026-11-29T21:00:00.000Z"}
        <---End paste
        """
        let token = RcloneService.parseAuthorizeToken(output: output)
        #expect(token == #"{"access_token":"ya29.a0ARrdaM-abc","token_type":"Bearer","refresh_token":"1//09xyz","expiry":"2026-11-29T21:00:00.000Z"}"#)
    }

    @Test func parseAuthorizeTokenWithoutMarkers() {
        #expect(RcloneService.parseAuthorizeToken(output: "nothing here") == nil)
        #expect(RcloneService.parseAuthorizeToken(output: "start --->\n\n<--- end") == nil)
    }

    // MARK: mount table

    @Test func parseMountTableWithRealLines() {
        let output = """
        /dev/disk1s1 on / (apfs, local, journaled)
        devfs on /dev (devfs, local, nobrowse)
        localhost:/tmp om3-src on /private/tmp/om3-mnt (nfs, nodev, nosuid, mounted by sulthonzh)
        map auto_home on /System/Volumes/Data/home (autofs, automounted, nobrowse)
        """
        let entries = RcloneService.parseMountTable(output)
        #expect(entries.count == 4)
        #expect(entries[2].mountPoint == "/private/tmp/om3-mnt")
        #expect(entries[2].fileSystem == "nfs")
        #expect(entries[2].source == "localhost:/tmp om3-src")
        #expect(entries[0].fileSystem == "apfs")
    }

    @Test func parseMountTableWithSpacesInVolumeName() {
        let output = "localhost:/ om-MyDrive on /Volumes/My Drive (nfs, nodev, nosuid, mounted by sulthonzh)"
        let entries = RcloneService.parseMountTable(output)
        #expect(entries.first?.mountPoint == "/Volumes/My Drive")
        #expect(entries.first?.fileSystem == "nfs")
    }

    @Test func normalizeMountPathResolvesTmpSymlink() {
        #expect(RcloneService.normalizeMountPath("/tmp/mnt") == "/private/tmp/mnt")
        #expect(RcloneService.normalizeMountPath("/Volumes/Drive") == "/Volumes/Drive")
    }

    // MARK: sanitizers

    @Test func volumeNameSanitizer() {
        #expect(VolumeNameSanitizer.sanitize("My Drive") == "My Drive")
        #expect(VolumeNameSanitizer.sanitize("  extra   spaces  ") == "extra spaces")
        #expect(VolumeNameSanitizer.sanitize(".hidden") == "hidden")
        #expect(VolumeNameSanitizer.sanitize("a/b:c") == "abc")
        #expect(VolumeNameSanitizer.sanitize("!!!") == "Drive")
        #expect(VolumeNameSanitizer.sanitize(String(repeating: "a", count: 100)).count == 64)
        #expect(VolumeNameSanitizer.sanitize("Drive.") == "Drive")
    }

    @Test func remoteNameSanitizer() {
        #expect(RemoteNameSanitizer.sanitize("Google Drive") == "google-drive")
        #expect(RemoteNameSanitizer.sanitize("My_Remote-2") == "my_remote-2")
        #expect(RemoteNameSanitizer.sanitize("!!!") == "drive")
        #expect(RemoteNameSanitizer.sanitize("Work.Secret.2026") == "work-secret-2026")
    }

    // MARK: RC credentials

    @Test func rcCredentialsAreRandomAndHex() {
        let a = RCCredentials.random()
        let b = RCCredentials.random()
        #expect(a.user != b.user)
        #expect(a.password != b.password)
        #expect(a.user.count == 32)
        #expect(a.password.count == 32)
        #expect(a.user.allSatisfy { $0.isHexDigit })
    }
}
