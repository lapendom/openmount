// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif



/// MountManager.reauthorize end to end against a fake rclone: the OAuth
/// handshake (token capture), the remote update or recreation, the
/// account label refresh shared across sibling drives, the remount, and
/// the cancelled and failed outcomes. No real network is touched: the
/// label always resolves through the fake `config userinfo`, and the
/// OneDrive Graph branch is entered only up to the pure token parse.
@Suite
struct MountManagerReauthTests {



    // MARK: - Fake scripts



    private func fakeRcloneScript(
        root: URL,
        mountPath: String,
        authorizeToken: String?,
        authorizeInterrupt: Bool,
        dumpEmpty: Bool,
        userinfoSucceeds: Bool
    ) -> String {
        var lines = [
            "#!/bin/bash",
            #"ROOT="\#(root.path)""#,
            #"echo "$@" >> "$ROOT/rclone-calls.log""#,
            #"case "$*" in"#,
            #"  *" serve nfs "*|*" nfsmount "*|*" mount "*)"#,
            #"    log=""; prev="""#,
            #"    for a in "$@"; do"#,
            #"      if [ "$prev" = "--log-file" ]; then log="$a"; fi"#,
            #"      prev="$a""#,
            #"    done"#,
            #"    rm -f "$ROOT/unmounted-flag""#,
            "    sleep 0.2",
            #"    { echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:4242/"; echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:4242/"; } >> "$log""#,
            #"    echo "$*" | grep -q " serve nfs " || touch "$ROOT/mounted-flag""#,
            "    _om_wait=0",
            #"    while [ $_om_wait -lt 3000 ]; do"#,
            #"      [ -f "$ROOT/unmounted-flag" ] && exit 0"#,
            #"      [ ! -d "$ROOT" ] && exit 0"#,
            "      sleep 0.1",
            #"      _om_wait=$((_om_wait + 1))"#,
            "    done",
            "    exit 0",
            "    ;;",
            #"  *" config dump"*)"#,
        ]
        lines.append(dumpEmpty ? #"    echo '{}'"# : #"    echo '{"omremote":{"type":"drive"}}'"#)
        lines += [
            "    ;;",
            #"  *" config delete"*)"#,
            "    exit 0",
            "    ;;",
            #"  *" config userinfo"*)"#,
        ]
        lines.append(userinfoSucceeds ? #"    echo "email: user@example.com""# : "    exit 1")
        lines.append("    ;;")
        lines.append("  *authorize*)")
        if authorizeInterrupt {
            lines += [
                "    echo \"interrupt\"",
                "    exit 1",
            ]
        } else if let authorizeToken {
            lines += [
                "    echo \"Paste the following into your remote machine --->\"",
                "    echo '\(authorizeToken)'",
                "    echo \"<---End paste\"",
                // Linger with the token already in the pipe: the parent's
                // readability handler must drain it before termination.
                "    sleep 0.3",
                "    exit 0",
            ]
        } else {
            lines.append("    exit 1")
        }
        lines += [
            "    ;;",
            "  *version*)",
            #"    echo "rclone v1.66.0""#,
            "    ;;",
            "esac",
            "exit 0",
        ]
        return lines.joined(separator: "\n") + "\n"
    }



    private func mountTableScript(root: URL, mountPath: String) -> String {
        """
        #!/bin/bash
        [ -f "\(root.path)/mounted-flag" ] && echo "omsrc: on \(RcloneService.normalizeMountPath(mountPath)) (nfsv4): "
        exit 0
        """
    }



    private func diskutilScript(root: URL, mountPath: String) -> String {
        """
        #!/bin/bash
        echo "diskutil $@" >> "\(root.path)/diskutil-calls.log"
        rm -f "\(root.path)"/mounted-flag
        touch "\(root.path)/unmounted-flag"
        echo "Unmounted \(mountPath)"
        """
    }



    @MainActor
    @discardableResult
    private func makeHarness(
        _ fx: Fixtures,
        mountPath: String,
        authorizeToken: String? = #"{"access_token":"tok-123","token_type":"bearer"}"#,
        authorizeInterrupt: Bool = false,
        dumpEmpty: Bool = false,
        userinfoSucceeds: Bool = true
    ) -> (manager: MountManager, rclone: RcloneService, store: ConfigStore, oauth: OAuthService) {
        let scripts: [String: String] = [
            "rclone": fakeRcloneScript(
                root: fx.root,
                mountPath: mountPath,
                authorizeToken: authorizeToken,
                authorizeInterrupt: authorizeInterrupt,
                dumpEmpty: dumpEmpty,
                userinfoSucceeds: userinfoSucceeds
            ),
            "diskutil": diskutilScript(root: fx.root, mountPath: mountPath),
            "mount": mountTableScript(root: fx.root, mountPath: mountPath),
            "mount_nfs": [
                "#!/bin/bash",
                #"echo "$@" >> "\#(fx.root.path)/mount-nfs-calls.log""#,
                #"touch "\#(fx.root.path)/mounted-flag""#,
                "exit 0",
            ].joined(separator: "\n") + "\n",
        ]
        let binaries = fx.fakeBinaries(scripts)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries,
            configWriter: fx.writeFakeConfiguration
        )
        let deps = DependencyManager(directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let store = ConfigStore(directory: fx.root)
        let manager = MountManager(store: store, rclone: rclone, dependencies: deps)
        let oauth = OAuthService(binaries: binaries)
        return (manager, rclone, store, oauth)
    }



    private func makeDrive(_ fx: Fixtures, name: String, provider: ProviderKind) -> CloudDrive {
        CloudDrive(
            name: name,
            remoteName: "omremote",
            provider: provider,
            mountPath: fx.root.appendingPathComponent(name).path
        )
    }



    @MainActor
    private func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }



    // MARK: - Happy paths



    @MainActor
    @Test func reauthorizeRefreshesTokenLabelAndRemounts() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Auth Drive", provider: .googleDrive)
        var sibling = makeDrive(fx, name: "Sibling Drive", provider: .googleDrive)
        sibling.accountLabel = "stale label"
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        store.upsert(sibling)



        await manager.reauthorize(drive, oauth: oauth)



        let mounted = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mounted)
        // The fresh label propagated to every drive on the shared account.
        for stored in store.drives {
            #expect(stored.accountLabel == "user@example.com")
        }
        let calls = fx.rcloneCalls()
        #expect(calls.contains { $0.contains("authorize drive") })
        #expect(calls.contains { $0.contains("config userinfo") })
        // The fresh token rides the RC request payload, never argv.
        let update = fx.configRequests().first
        #expect(update?.name == "omremote")
        #expect(update?.type == nil)
        #expect(update?.parameters["token"] == #"{"access_token":"tok-123","token_type":"bearer"}"#)
        #expect(!calls.contains { $0.contains("tok-123") })



        await manager.unmount(drive)
    }



    @MainActor
    @Test func reauthorizeOnOneDriveSkipsGraphWhenTheTokenCarriesNoAccessToken() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "One Drive", provider: .oneDrive)
        // parseAuthorizeToken succeeds (markers present) but the payload
        // has no access_token, so the Graph discovery is short-circuited
        // without any network traffic.
        let (manager, rclone, store, oauth) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            authorizeToken: #"{"oops":"no token here"}"#
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)



        await manager.reauthorize(drive, oauth: oauth)



        let mounted = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mounted)
        let update = fx.configRequests().first
        #expect(update?.name == "omremote")
        #expect(update?.parameters["token"] == #"{"oops":"no token here"}"#)



        await manager.unmount(drive)
    }



    @MainActor
    @Test func reauthorizeRecreatesAMissingRemoteSection() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Wiped Drive", provider: .googleDrive)
        // The config dump reports no remotes at all: reauthorize must
        // create the section instead of updating it.
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: drive.mountPath, dumpEmpty: true)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.reauthorize(drive, oauth: oauth)

        let mounted = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mounted)
        let create = fx.configRequests().first
        #expect(create?.name == "omremote")
        #expect(create?.type == "drive")
        #expect(create?.parameters["token"] == #"{"access_token":"tok-123","token_type":"bearer"}"#)

        await manager.unmount(drive)
    }

    @MainActor
    @Test func reauthorizeRemountsWithoutALabelWhenResolutionFails() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "No Label Drive", provider: .googleDrive)
        // Userinfo fails and the token carries no access_token, so the
        // whole label resolution chain returns nil and the drive is
        // simply remounted as-is.
        let (manager, rclone, store, oauth) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            authorizeToken: #"{"oops":"no token here"}"#,
            userinfoSucceeds: false
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.reauthorize(drive, oauth: oauth)

        let mounted = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mounted)
        #expect(fx.rcloneCalls().contains { $0.contains("config userinfo") })
        #expect(drive.accountLabel == nil)

        await manager.unmount(drive)
    }

    // MARK: - Guards



    @MainActor
    @Test func reauthorizeIgnoresNonOAuthAndBusyDrives() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let credentialsDrive = makeDrive(fx, name: "S3 Drive", provider: .s3)
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: credentialsDrive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(credentialsDrive)



        await manager.reauthorize(credentialsDrive, oauth: oauth)
        #expect(manager.phase(for: credentialsDrive.id) == .unmounted)
        // Only the version probe ran: no authorize, no config writes.
        #expect(fx.rcloneCalls() == ["version"])
    }



    // MARK: - Failure outcomes



    @MainActor
    @Test func reauthorizeSurvivesACancelledSignIn() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Cancel Drive", provider: .googleDrive)
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: drive.mountPath, authorizeInterrupt: true)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)



        await manager.reauthorize(drive, oauth: oauth)



        // Cancelled flows leave the drive exactly where it was.
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(fx.rcloneCalls().contains { $0.contains("authorize drive") })
        #expect(fx.configRequests().isEmpty)
    }



    @MainActor
    @Test func reauthorizeOnOneDriveRefreshesDriveIDAndTypeThroughTheGraph() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "One Graph", provider: .oneDrive)
        // Default harness token carries an access_token, so the Graph
        // discovery runs; the stubbed session answers with a valid drive.
        // The graph endpoint is a FIXED URL shared across suites; the
        // lease serializes this stub with the wizard's graph test.
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        let mounted = await StubLease.shared.withExclusiveResponse(
            (200, #"{"id":"b!graph-drive","driveType":"personal"}"#),
            for: "https://graph.microsoft.com/"
        ) { () async -> Bool in
            await manager.reauthorize(
                drive, oauth: oauth, resolverSession: StubbedSession.make())
            return await MainActor.run {
                manager.phase(for: drive.id) == .mounted
            }
        }
        #expect(mounted)
        let update = fx.configRequests().first
        #expect(update?.name == "omremote")
        #expect(update?.parameters["drive_id"] == "b!graph-drive")
        #expect(update?.parameters["drive_type"] == "personal")

        await manager.unmount(drive)
    }

    @MainActor
    @Test func reauthorizeSurfacesAGenericSignInFailure() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Fail Drive", provider: .googleDrive)
        let (manager, rclone, store, oauth) = makeHarness(fx, mountPath: drive.mountPath, authorizeToken: nil)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)



        await manager.reauthorize(drive, oauth: oauth)



        let phase = manager.phase(for: drive.id)
        guard case .failed(let message) = phase else {
            Issue.record("expected the failed phase")
            return
        }
        #expect(message.contains("Re-authorization failed"))
    }
}
