import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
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

    @Test func mountStartupDistinguishesRestoreAndNFSReadiness() {
        let startup = MountStartupLog()
        #expect(startup.snapshot.progress == .connecting)
        startup.consume("NOTICE: Serving remote control on http://127.0.0.1:5551/")
        startup.consume("INFO : file: vfs cache: queuing for upload in 5s")
        #expect(startup.snapshot.port == 5551)
        #expect(startup.snapshot.progress == .restoringUploads)
        startup.consume("NOTICE: NFS Server running at 127.0.0.1:5552")
        startup.consume("INFO : file: vfs cache: queuing for upload in 5s")
        #expect(startup.snapshot.progress == .waitingForVolume)
        startup.consume("CRITICAL: mount refused")
        #expect(startup.snapshot.error == "mount refused")
    }

    @Test func uploadStatsDoNotTreatFailuresOrUnknownCountersAsDrained() throws {
        let decoder = JSONDecoder()
        func decode(_ json: String) throws -> UploadStatus? {
            try decoder.decode(VFSStats.self, from: Data(json.utf8)).diskCache?.uploadStatus
        }
        #expect(try decode(#"{"diskCache":{"uploadsQueued":0,"uploadsInProgress":0,"erroredFiles":0}}"#)?.isDrained == true)
        #expect(try decode(#"{"diskCache":{"uploadsQueued":0,"uploadsInProgress":0,"erroredFiles":1}}"#)?.isDrained == false)
        #expect(try decode(#"{"diskCache":{"uploadsQueued":0,"uploadsInProgress":0,"outOfSpace":true}}"#)?.isDrained == false)
        #expect(try decode(#"{"diskCache":{"uploadsQueued":1,"uploadsInProgress":0}}"#)?.isDrained == false)
        #expect(try decode(#"{"diskCache":{"uploadsQueued":0}}"#) == nil)
    }

    @Test func batchComparisonIsOneWayAndFlagsDuplicateRemotePaths() throws {
        let decoder = JSONDecoder()
        let local = try decoder.decode([BatchFile].self, from: Data(#"[{"Path":"same","Size":7},{"Path":"missing","Size":9},{"Path":"duplicate","Size":9},{"Path":"changed","Size":12}]"#.utf8))
        let remote = try decoder.decode([BatchFile].self, from: Data(#"[{"Path":"same","Size":7},{"Path":"duplicate","Size":9},{"Path":"duplicate","Size":9},{"Path":"changed","Size":15},{"Path":"remote-only","Size":22}]"#.utf8))
        let result = BatchAudit(local: local, remote: remote)
        #expect(result.matchingCount == 1)
        #expect(result.missing.map(\.path) == ["missing"])
        #expect(result.mismatched.map(\.path) == ["changed", "duplicate"])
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

    @Test func folderRefreshPathsAreRelativeToTheDrive() {
        let root = "/Volumes/My Drive"
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: root), mountPath: root) == "")
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root)/实验 data/output"), mountPath: root) == "实验 data/output")
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root) 2/output"), mountPath: root) == nil)
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root)/../outside"), mountPath: root) == nil)
    }

    @Test func folderRefreshReportsDirectorySpecificFailures() throws {
        let decoder = JSONDecoder()
        let response = try decoder.decode(VFSRefreshReply.self, from: Data(#"{"result":{"":"OK","missing":"directory not found"}}"#.utf8))
        try response.checkDirectory("")
        #expect(throws: RcloneError.self) { try response.checkDirectory("missing") }
        #expect(throws: RcloneError.self) { try response.checkDirectory("unreported") }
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

    // MARK: account identity - rclone config userinfo

    @Test func parseUserInfoFromJSONOutput() {
        let output = """
        {
            "email": "me@example.com",
            "name": "John Doe"
        }
        """
        let identity = RcloneService.parseUserInfo(output: output)
        #expect(identity?.email == "me@example.com")
        #expect(identity?.name == "John Doe")
        #expect(identity?.label == "me@example.com")
    }

    @Test func parseUserInfoFromAlignedKeyValueLines() {
        // rclone's own printer: keys sorted, right-aligned to the longest
        // key width (fmt "%*s: %s").
        let output = """
        AccountType: PERSONAL
              Email: me@example.com
               Name: John Doe
        """
        let identity = RcloneService.parseUserInfo(output: output)
        #expect(identity?.email == "me@example.com")
        #expect(identity?.name == "John Doe")
    }

    @Test func parseUserInfoKeyMatchingIsCaseInsensitive() {
        let identity = RcloneService.parseUserInfo(output: "EMAIL: a@b.c\nname: Zed")
        #expect(identity?.email == "a@b.c")
        #expect(identity?.label == "a@b.c")
    }

    @Test func parseUserInfoFallsBackToNameOnly() {
        let identity = RcloneService.parseUserInfo(output: "Name: Zed")
        #expect(identity?.email == nil)
        #expect(identity?.label == "Zed")
    }

    @Test func parseUserInfoWithLeadingNoiseBeforeJSON() {
        let output = "2026/11/30 16:00:00 NOTICE: something\n{\"email\":\"x@y.z\"}\n"
        #expect(RcloneService.parseUserInfo(output: output)?.email == "x@y.z")
    }

    @Test(arguments: ["", "rclone broke", "{}", "Email:   \nName:  "])
    func parseUserInfoRejectsUnusableOutput(_ output: String) {
        #expect(RcloneService.parseUserInfo(output: output) == nil)
    }

    // MARK: account identity - provider token lookup (plan B)

    @Test func parseAccessTokenFromAuthorizeBlob() {
        let blob = #"{"access_token":"ya29.a0ARrdaM","token_type":"Bearer","refresh_token":"1//09xyz","expiry":"2026-11-30T21:00:00.000Z"}"#
        #expect(AccountIdentityResolver.parseAccessToken(from: blob) == "ya29.a0ARrdaM")
    }

    @Test(arguments: ["", "not json", #"{"token_type":"Bearer"}"#, #"{"access_token":""}"#])
    func parseAccessTokenRejectsUnusableBlobs(_ blob: String) {
        #expect(AccountIdentityResolver.parseAccessToken(from: blob) == nil)
    }

    @Test func googleEmailFromAboutResponse() {
        let data = Data(#"{"user":{"emailAddress":"me@gmail.com"}}"#.utf8)
        #expect(AccountIdentityResolver.googleEmail(from: data) == "me@gmail.com")
    }

    @Test func googleEmailRejectsMalformedResponses() {
        #expect(AccountIdentityResolver.googleEmail(from: Data("garbage".utf8)) == nil)
        #expect(AccountIdentityResolver.googleEmail(from: Data(#"{"user":{}}"#.utf8)) == nil)
        #expect(AccountIdentityResolver.googleEmail(from: Data(#"{"user":{"emailAddress":""}}"#.utf8)) == nil)
    }

    @Test func dropboxEmailFromAccountResponse() {
        let data = Data(#"{"account_id":"dbid:AAA","email":"me@dropbox.com","name":{"display_name":"Me"}}"#.utf8)
        #expect(AccountIdentityResolver.dropboxEmail(from: data) == "me@dropbox.com")
    }

    @Test func dropboxEmailRejectsMalformedResponses() {
        #expect(AccountIdentityResolver.dropboxEmail(from: Data("nope".utf8)) == nil)
        #expect(AccountIdentityResolver.dropboxEmail(from: Data(#"{"email":""}"#.utf8)) == nil)
    }

    @Test func microsoftEmailFromJWTPayload() {
        // Entra-style access token: header.payload.signature. The payload
        // carries preferred_username. Fixture uses standard base64; the
        // parser normalizes base64url variants.
        let payload = #"{"aud":"https://graph.microsoft.com","preferred_username":"me@outlook.com"}"#
        let encoded = Data(payload.utf8).base64EncodedString()
        let jwt = "eyJhbGciOiJSUzI1NiJ9.\(encoded).c2lnbmF0dXJl"
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: jwt) == "me@outlook.com")
    }

    @Test func microsoftEmailReadsFallbackClaims() {
        let payload = #"{"email":"me@hotmail.com"}"#
        let encoded = Data(payload.utf8).base64EncodedString()
        let jwt = "h.\(encoded).s"
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: jwt) == "me@hotmail.com")
    }

    @Test func microsoftEmailRejectsOpaqueOrClaimlessTokens() {
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "opaque-access-token-without-segments") == nil)
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "a.b") == nil)
        // Valid JWT shape, but the payload carries no identity claims.
        let payload = #"{"aud":"https://graph.microsoft.com"}"#
        let jwt = "h.\(Data(payload.utf8).base64EncodedString()).s"
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: jwt) == nil)
    }

    // MARK: OAuth stale sign-in detection

    @Test func authorizeProcessLinesParsePidsAndCommands() {
        let output = """
        90088 /usr/local/bin/rclone authorize drive
        91234 /usr/local/bin/rclone nfsmount gdrive: /Volumes/Drive --volname Drive
        99999 /Users/x/Library/Application Support/OpenMount/bin/rclone authorize onedrive
        not-a-pid garbage line
        """
        let pairs = OAuthService.parseAuthorizeProcessLines(output)
        #expect(pairs.count == 3)
        #expect(pairs[0].pid == 90088)
        #expect(pairs[0].command == "/usr/local/bin/rclone authorize drive")
        #expect(pairs[2].pid == 99999)
        #expect(pairs[2].command.contains("authorize onedrive"))
    }

    @Test func authorizeProcessLinesRejectEmptyOutput() {
        #expect(OAuthService.parseAuthorizeProcessLines("").isEmpty)
        #expect(OAuthService.parseAuthorizeProcessLines("no digits at start\n\n").isEmpty)
    }

    @Test func portConflictDetectionMatchesRcloneFatalError() {
        #expect(OAuthService.outputIndicatesPortConflict(
            "2026/12/01 05:53:41 CRITICAL: Fatal error: config failed to refresh token: failed to start auth webserver: listen tcp 127.0.0.1:53682: bind: address already in use"
        ))
        #expect(!OAuthService.outputIndicatesPortConflict("NOTICE: Log in and authorize rclone for access"))
        #expect(!OAuthService.outputIndicatesPortConflict(""))
    }

    // MARK: OneDrive drive discovery (required, not best-effort)

    @Test func parseOneDriveDriveFromMeDriveResponse() {
        let data = Data(#"{"id":"b!abc123","driveType":"personal","name":"OneDrive","owner":{"user":{"displayName":"Me"}}}"#.utf8)
        let drive = AccountIdentityResolver.parseOneDriveDrive(from: data)
        #expect(drive?.id == "b!abc123")
        #expect(drive?.driveType == "personal")
    }

    @Test func parseOneDriveDriveBusinessDrive() {
        let data = Data(#"{"id":"d-xyz","driveType":"business"}"#.utf8)
        let drive = AccountIdentityResolver.parseOneDriveDrive(from: data)
        #expect(drive?.id == "d-xyz")
        #expect(drive?.driveType == "business")
    }

    @Test func parseOneDriveDriveRejectsUnusableResponses() {
        #expect(AccountIdentityResolver.parseOneDriveDrive(from: Data("garbage".utf8)) == nil)
        #expect(AccountIdentityResolver.parseOneDriveDrive(from: Data(#"{}"#.utf8)) == nil)
        // Missing driveType: rclone requires both drive_id and drive_type.
        #expect(AccountIdentityResolver.parseOneDriveDrive(from: Data(#"{"id":"x"}"#.utf8)) == nil)
        // Empty values are as bad as missing ones.
        #expect(AccountIdentityResolver.parseOneDriveDrive(from: Data(#"{"id":"","driveType":"personal"}"#.utf8)) == nil)
    }

    // MARK: Adopted session selection

    @Test func selectAdoptedSessionPrefersSessionPIDWhenMultipleRcloneProcessesMatch() {
        let creds = RCCredentials(user: "u", password: "p")
        let session = MountManager.MountSession(pid: 58857, port: 59107, credentials: creds)
        let adopted = MountManager.selectAdoptedSession(pids: [45129, 58857], session: session)
        #expect(adopted?.pid == 58857)
        #expect(adopted?.session == session)
    }

    @Test func selectAdoptedSessionFallsBackToLatestPIDWithoutValidSession() {
        let creds = RCCredentials(user: "u", password: "p")
        let staleSession = MountManager.MountSession(pid: 99999, port: 59107, credentials: creds)
        let adopted = MountManager.selectAdoptedSession(pids: [45129, 58857], session: staleSession)
        #expect(adopted?.pid == 58857)
        #expect(adopted?.session == nil)
        #expect(MountManager.selectAdoptedSession(pids: [], session: staleSession) == nil)
    }

    // MARK: Single-instance version matching

    @MainActor
    @Test func singleInstanceMatchingRequiresSameVersionAndBuild() {
        let v020b7 = AppVersionIdentity(shortVersion: "0.2.0", buildVersion: "7")
        let v020b6 = AppVersionIdentity(shortVersion: "0.2.0", buildVersion: "6")
        let v030b7 = AppVersionIdentity(shortVersion: "0.3.0", buildVersion: "7")
        let recorded = RunningInstanceRecord(pid: 1234, identity: v020b6)

        #expect(SingleInstanceCoordinator.matches(current: v020b7, candidatePID: 5678, candidateBundleIdentity: v020b7, recorded: nil))
        #expect(!SingleInstanceCoordinator.matches(current: v020b7, candidatePID: 5678, candidateBundleIdentity: v020b6, recorded: nil))
        #expect(!SingleInstanceCoordinator.matches(current: v020b7, candidatePID: 5678, candidateBundleIdentity: v030b7, recorded: nil))
        // Recorded in-memory identity wins even if the on-disk bundle was replaced.
        #expect(!SingleInstanceCoordinator.matches(current: v020b7, candidatePID: 1234, candidateBundleIdentity: v020b7, recorded: recorded))
        #expect(SingleInstanceCoordinator.matches(current: v020b6, candidatePID: 1234, candidateBundleIdentity: v020b7, recorded: recorded))
        #expect(AppVersionIdentity(infoDictionary: ["CFBundleShortVersionString": "0.2.0"]) == nil)
    }
}
