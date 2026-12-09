// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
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

    // MARK: mount failure summaries (D1: real causes in row messages)

    @Test func failureSummaryExtractsErrorLines() {
        let log = """
        2026/12/01 09:00:00 INFO  : vfs cache: cleaned: objects 0
        2026/12/01 09:00:01 ERROR : mount helper error: mount failed
        2026/12/01 09:00:01 CRITICAL: Failed to create file system "never:": didn't find section in config file
        2026/12/01 09:00:02 NOTICE: something else
        """
        let summary = RcloneService.failureSummary(fromLog: log)
        #expect(summary.contains("mount helper error"))
        #expect(summary.contains("didn't find section"))
        #expect(!summary.contains("INFO"))
        #expect(!summary.contains("2026/"))  // timestamps stripped
    }

    @Test func failureSummaryRedactsUnsafeLines() {
        let log = """
        2026/12/01 09:00:00 ERROR : token {"access_token":"secretish"} rejected
        2026/12/01 09:00:01 ERROR : connection refused
        """
        let summary = RcloneService.failureSummary(fromLog: log)
        #expect(!summary.contains("access_token"))
        #expect(summary.contains("connection refused"))
    }

    @Test func failureSummaryKeepsOnlyTheLastLines() {
        var lines: [String] = []
        for i in 1...6 {
            lines.append("2026/12/01 09:00:0\(i) ERROR : failure number \(i)")
        }
        let summary = RcloneService.failureSummary(fromLog: lines.joined(separator: "\n"))
        #expect(summary.contains("failure number 4"))
        #expect(summary.contains("failure number 6"))
        #expect(!summary.contains("failure number 1"))
    }

    // MARK: log redaction (shaped-only password matching)

    @Test func logRedactionKeepsAuthMethodTextButRedactsSecrets() {
        // rclone's SSH auth failure names the attempted methods - the
        // cause a user NEEDS to see; only value-shaped secrets go.
        #expect(LogRedaction.isSafe(line: "2026/12/01 ERROR : ssh: attempted methods [none password]"))
        #expect(LogRedaction.isSafe(line: "ERROR: invalid_grant: refresh token expired"))
        // Value-shaped secrets are redacted.
        #expect(!LogRedaction.isSafe(line: "ERROR: password=hunter2 rejected"))
        #expect(!LogRedaction.isSafe(line: "ERROR: password: hunter2 rejected"))
        #expect(!LogRedaction.isSafe(line: "{\"password\":\"secret\"}"))
        #expect(!LogRedaction.isSafe(line: "access_token=ya29.abc"))
        #expect(!LogRedaction.isSafe(line: "--->"))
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
}
