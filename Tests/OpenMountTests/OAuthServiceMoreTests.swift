// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import Darwin

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// OAuthService against fake rclone binaries: the authorize handshake
/// (token capture, busy guard, cancel, port conflict, spawn failure),
/// the orphaned sign-in sweep with pids only ever at 4000000+, and the
/// offline account-identity resolver.
@Suite
struct OAuthServiceMoreTests {

    private func readLines(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - Errors

    @Test func oauthErrorDescriptionsCoverEveryCase() {
        #expect(OAuthError.cancelled.errorDescription == "Sign-in was cancelled.")
        #expect(OAuthError.busy.errorDescription?.contains("already in progress") == true)

        let notParsed = OAuthError.tokenNotParsed(
            output: "safe line\n{\"access_token\":\"x\"}\n---> marker\n<--- end"
        ).errorDescription ?? ""
        #expect(notParsed.contains("Sign-in did not produce a token."))
        #expect(notParsed.contains("safe line"))
        #expect(!notParsed.contains("access_token"))
        #expect(!notParsed.contains("--->"))

        let portBusy = OAuthError.redirectPortBusy(hint: "pid 4000001").errorDescription ?? ""
        #expect(portBusy.contains("port 53682 is already in use"))
        #expect(portBusy.contains("pid 4000001"))
        #expect(OAuthError.redirectPortBusy(hint: "").errorDescription?.contains("in use") == true)
    }

    // MARK: - authorize

    @MainActor
    @Test func authorizeCapturesTokenBetweenMarkers() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone(stdout: [
            "Paste the following into your remote machine --->",
            #"{"access_token":"tok-123"}"#,
            "<---End paste",
        ]))
        let oauth = OAuthService(binaries: fx.fakeBinaries([:]))
        #expect(oauth.phase == .idle)

        let token = try await oauth.authorize(provider: .googleDrive, rclone: rclone)
        #expect(token == #"{"access_token":"tok-123"}"#)
        #expect(oauth.phase == .captured)
        // The rclone argv carried the provider's authorize command.
        #expect(fx.rcloneCalls().contains("authorize drive"))
    }

    @MainActor
    @Test func authorizeReportsTokenNotParsed() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone(stdout: ["finished with no markers"], exitCode: 0))
        let oauth = OAuthService(binaries: fx.fakeBinaries([:]))

        do {
            _ = try await oauth.authorize(provider: .googleDrive, rclone: rclone)
            Issue.record("expected a token parse failure")
        } catch {
            #expect(error.localizedDescription.contains("Sign-in did not produce a token."))
            #expect(error.localizedDescription.contains("finished with no markers"))
        }
        #expect(oauth.phase == .failed("Sign-in finished without a token."))
    }

    @MainActor
    @Test func authorizeRejectsSecondRunAndCancelEndsTheFirst() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone(slowSeconds: 3))
        let oauth = OAuthService(binaries: fx.fakeBinaries([:]))

        async let first = oauth.authorize(provider: .dropbox, rclone: rclone)
        // Poll until the first sign-in reaches the browser-wait phase:
        // async-let start timing varies by runner (a fixed sleep asserted
        // .idle on the CI runner before the child task had begun).
        let phaseDeadline = Date().addingTimeInterval(10)
        while oauth.phase != .waitingForBrowser && Date() < phaseDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(oauth.phase == .waitingForBrowser)

        do {
            _ = try await oauth.authorize(provider: .dropbox, rclone: rclone)
            Issue.record("expected the busy guard")
        } catch {
            #expect(error.localizedDescription.contains("already in progress"))
        }

        oauth.cancel()
        do {
            _ = try await first
            Issue.record("expected a cancellation")
        } catch {
            #expect(error.localizedDescription.contains("Sign-in was cancelled"))
        }
        #expect(oauth.phase == .failed("Sign-in cancelled."))
    }

    @MainActor
    @Test func authorizeDetectsTheFixedPortConflict() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone(stdout: [
            "2026/12/01 10:00:00 Fatal error: listen tcp 127.0.0.1:53682: bind: address already in use",
        ], exitCode: 1))
        let oauth = OAuthService(binaries: fx.fakeBinaries([:]))

        do {
            _ = try await oauth.authorize(provider: .oneDrive, rclone: rclone)
            Issue.record("expected a port conflict error")
        } catch {
            #expect(error.localizedDescription.contains("port 53682 is already in use"))
        }
        #expect(oauth.phase == .failed("Sign-in port busy."))
    }

    @MainActor
    @Test func authorizeResetsPhaseWhenTheProcessCannotSpawn() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries(["rclone": "#!/nonexistent-om-test-interpreter\nexit 0"])
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        let oauth = OAuthService(binaries: fx.fakeBinaries([:]))

        do {
            _ = try await oauth.authorize(provider: .googleDrive, rclone: rclone)
            Issue.record("expected a spawn failure")
        } catch {
            #expect(error.localizedDescription.contains("Could not run"))
        }
        #expect(oauth.phase == .idle)
    }

    // MARK: - Orphaned sign-in sweep

    @MainActor
    @Test func clearOrphanedSignInsSignalsOnlyDeadParentOrphans() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclonePath = fx.fakeRclone().path
        let pgrepScript = """
        #!/bin/bash
        echo "4000001 \(rclonePath) authorize drive"
        echo "4000002 \(rclonePath) authorize drive"
        echo "4000003 \(rclonePath) authorize"
        echo "4000004 /usr/bin/other-rclone authorize drive"
        echo "4000005 \(rclonePath) config show"
        """
        let psScript = """
        #!/bin/bash
        echo "ps $@" >> "\(fx.root.path)/ps-calls.log"
        if [ "$4" = "4000001" ]; then
          echo "      1"
        else
          echo "\(getpid())"
        fi
        """
        let binaries = fx.fakeBinaries(["pgrep": pgrepScript, "ps": psScript])
        let oauth = OAuthService(binaries: binaries)

        await oauth.clearOrphanedSignIns(binaryPath: rclonePath)

        // The parent of every matching candidate was checked via ps; the
        // orphan with parent 1 was signaled (harmless no-op: no real
        // process carries a 4000000+ pid). Foreign binaries and lines
        // without the authorize subcommand never reach ps.
        let psCalls = readLines(fx.root.appendingPathComponent("ps-calls.log"))
        #expect(psCalls.count == 3)
        #expect(psCalls.contains { $0.contains("4000001") })
        #expect(psCalls.contains { $0.contains("4000002") })
        #expect(psCalls.contains { $0.contains("4000003") })
        #expect(!psCalls.contains { $0.contains("4000004") })
        #expect(!psCalls.contains { $0.contains("4000005") })
    }

    @MainActor
    @Test func clearOrphanedSignInsSurvivesAPgrepLaunchFailure() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries(["pgrep": "#!/bin/bash\nexit 0", "ps": "#!/bin/bash\nexit 0"])
        // pgrep exists but is not executable: Shell.run throws, the sweep
        // must return without touching anything.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: fx.root.appendingPathComponent("fake-bin/pgrep").path
        )
        let oauth = OAuthService(binaries: binaries)
        await oauth.clearOrphanedSignIns(binaryPath: "/unused")
        #expect(!FileManager.default.fileExists(atPath: fx.root.appendingPathComponent("ps-calls.log").path))
    }

    // MARK: - AccountIdentityResolver (offline)

    @Test func microsoftEmailRejectsMalformedPayloads() {
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "hdr.!!!not-base64!!!.sig") == nil)
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "hdr..sig") == nil)
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "only-two.parts") == nil)
        let payloadWithoutIdentity = Data(#"{"preferred_username":"","email":null}"#.utf8).base64EncodedString()
        #expect(AccountIdentityResolver.microsoftEmail(fromAccessToken: "hdr.\(payloadWithoutIdentity).sig") == nil)
    }

    @MainActor
    @Test func resolvePrefersRcloneUserInfo() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        case "$*" in
          *userinfo*)
            echo "email: someone@example.com"
            echo "Name: Some One"
            exit 0
            ;;
        esac
        exit 0
        """
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries(["rclone": script])
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let label = await AccountIdentityResolver.resolve(
            provider: .googleDrive,
            remoteName: "gdrive",
            tokenJSON: nil,
            rclone: rclone
        )
        #expect(label == "someone@example.com")
    }

    @MainActor
    @Test func resolveDegradesWithoutUserInfoTokenOrOAuth() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone(stdout: ["no identity here"], exitCode: 1))

        // UserInfo unavailable and the provider is not OAuth: nothing to
        // resolve.
        #expect(await AccountIdentityResolver.resolve(
            provider: .s3, remoteName: "bucket", tokenJSON: nil, rclone: rclone
        ) == nil)
        // OAuth provider whose token blob does not parse.
        #expect(await AccountIdentityResolver.resolve(
            provider: .googleDrive, remoteName: nil, tokenJSON: "not json", rclone: rclone
        ) == nil)
        // UserInfo unavailable, no token at all.
        #expect(await AccountIdentityResolver.resolve(
            provider: .googleDrive, remoteName: nil, tokenJSON: nil, rclone: rclone
        ) == nil)

        #expect(AccountIdentityResolver.parseAccessToken(from: "not json") == nil)
        #expect(AccountIdentityResolver.parseAccessToken(from: #"{"access_token":""}"#) == nil)
        #expect(AccountIdentityResolver.parseAccessToken(from: #"{"access_token":"abc"}"#) == "abc")
    }

    @MainActor
    @Test func resolveOneDriveDecodesTheTokenJwtOffline() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        await rclone.updateBinary(fx.fakeRclone())

        let payload = Data(#"{"preferred_username":"me@corp.com"}"#.utf8).base64EncodedString()
        let tokenJSON = #"{"access_token":"hdr.\#(payload).sig"}"#
        let label = await AccountIdentityResolver.resolve(
            provider: .oneDrive,
            remoteName: nil,
            tokenJSON: tokenJSON,
            rclone: rclone
        )
        #expect(label == "me@corp.com")
    }

    /// Provider lookups fail closed on HTTP errors: all three surfaces
    /// return nil on non-2xx (stubbed transports, no live network).
    @Test func providerNetworkLookupsFailClosedOnHTTPErrors() async {
        let oneDrive = "https://graph.microsoft.com/"
        let google = "https://www.googleapis.com/"
        let dropbox = "https://api.dropboxapi.com/"
        await StubLease.shared.withExclusiveResponse((503, "boom"), for: oneDrive) {
            let drive = await AccountIdentityResolver.oneDriveDefaultDrive(
                accessToken: "bogus", session: StubbedSession.make())
            #expect(drive == nil)
        }
        await StubLease.shared.withExclusiveResponse((401, "denied"), for: google) {
            let email = await AccountIdentityResolver.googleEmail(
                accessToken: "bogus", session: StubbedSession.make())
            #expect(email == nil)
        }

        await StubLease.shared.withExclusiveResponse((404, "nope"), for: dropbox) {
            let dropboxEmail = await AccountIdentityResolver.dropboxEmail(
                accessToken: "bogus", session: StubbedSession.make())
            #expect(dropboxEmail == nil)
        }
    }

    /// resolve() reaches the provider lookups when no remote identity is
    /// available: hermetic through the session seam.
    @MainActor
    @Test func resolveFallsThroughToProviderLookups() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )

        await StubLease.shared.withExclusiveResponse(
            (200, #"{"user":{"emailAddress":"who@gmail.example"}}"#),
            for: "https://www.googleapis.com/"
        ) {
            let googleLabel = await AccountIdentityResolver.resolve(
                provider: .googleDrive, remoteName: nil,
                tokenJSON: #"{"access_token":"tok"}"#, rclone: rclone,
                session: StubbedSession.make())
            #expect(googleLabel == "who@gmail.example")
        }

        await StubLease.shared.withExclusiveResponse(
            (200, #"{"email":"who@dropbox.example"}"#),
            for: "https://api.dropboxapi.com/"
        ) {
            let dropboxLabel = await AccountIdentityResolver.resolve(
                provider: .dropbox, remoteName: nil,
                tokenJSON: #"{"access_token":"tok"}"#, rclone: rclone,
                session: StubbedSession.make())
            #expect(dropboxLabel == "who@dropbox.example")
        }
    }
}
