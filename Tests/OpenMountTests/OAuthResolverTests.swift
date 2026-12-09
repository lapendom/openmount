// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Resolver success paths and the provider-kind branches of resolve(),
/// driven through the session seam (tests inject a stubbed transport;
/// the default stays the token-private ephemeral session).
@Suite
struct OAuthResolverTests {

    @MainActor
    @Test func resolveReturnsNilForCredentialProviders() async {
        // s3/sftp never carry an OAuth identity; no rclone interaction
        // happens because remoteName is nil.
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"))
        #expect(await AccountIdentityResolver.resolve(provider: .s3, remoteName: nil, tokenJSON: nil, rclone: rclone) == nil)
        #expect(await AccountIdentityResolver.resolve(provider: .sftp, remoteName: nil, tokenJSON: #"{"access_token":"x"}"#, rclone: rclone) == nil)
    }

    @MainActor
    @Test func oneDriveDefaultDriveParsesASuccessfulResponse() async {
        await StubLease.shared.withExclusiveResponse(
            (200, #"{"id":"b!abc","driveType":"personal","name":"OneDrive"}"#),
            for: "https://graph.microsoft.com/"
        ) {
            let drive = await AccountIdentityResolver.oneDriveDefaultDrive(
                accessToken: "t", session: StubbedSession.make())
            #expect(drive == OneDriveDrive(id: "b!abc", driveType: "personal"))
        }
    }

    @Test func googleEmailParsesASuccessfulResponse() async {
        await StubLease.shared.withExclusiveResponse(
            (200, #"{"user":{"emailAddress":"who@example.com"}}"#),
            for: "https://www.googleapis.com/"
        ) {
            let email = await AccountIdentityResolver.googleEmail(
                accessToken: "t", session: StubbedSession.make())
            #expect(email == "who@example.com")
        }
    }

    @Test func dropboxEmailParsesASuccessfulResponse() async {
        await StubLease.shared.withExclusiveResponse(
            (200, #"{"email":"who@dropbox.example"}"#),
            for: "https://api.dropboxapi.com/"
        ) {
            let email = await AccountIdentityResolver.dropboxEmail(
                accessToken: "t", session: StubbedSession.make())
            #expect(email == "who@dropbox.example")
        }
    }
}
