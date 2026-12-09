// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import CryptoKit

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// DependencyManager against fake binaries, fake brew/unzip/xattr/
/// osascript scripts, and stubbed HTTP: detection refresh, Homebrew and
/// direct-download rclone installs with checksum verification, managed
/// selfupdate, and the FUSE-T release pipeline.
@Suite
struct DependencyManagerMoreTests {

    // MARK: - Helpers

    private func readLines(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    @discardableResult
    private func writeExec(_ fx: Fixtures, _ relative: String, _ body: String) -> URL {
        let url = fx.root.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? body.data(using: .utf8)?.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @MainActor
    private func makeManager(_ fx: Fixtures, scripts: [String: String] = [:]) -> DependencyManager {
        DependencyManager(
            directory: fx.root,
            binaries: fx.fakeBinaries(scripts),
            session: StubbedSession.make()
        )
    }

    /// The unzip fake the download tests share: recreates both arch
    /// folders with a runnable rclone inside the -d work directory.
    private func unzipScript(_ fx: Fixtures, folder: String, exitCode: Int32 = 0, stderr: String = "") -> String {
        """
        #!/bin/bash
        echo "unzip $@" >> "\(fx.root.path)/unzip-calls.log"
        d=""
        while [ $# -gt 0 ]; do
          if [ "$1" = "-d" ]; then d="$2"; fi
          shift
        done
        mkdir -p "$d/\(folder)"
        printf '#!/bin/bash\\necho "rclone v9.9.9"\\n' > "$d/\(folder)/rclone"
        chmod 755 "$d/\(folder)/rclone"
        echo "\(stderr)" >&2
        exit \(exitCode)
        """
    }

    // MARK: - Errors and state

    @Test func dependencyErrorDescriptionsCoverEveryCase() {
        #expect(
            DependencyError.brewNotFound.errorDescription
                == "Homebrew was not found. Use the direct download instead."
        )
        #expect(DependencyError.downloadFailed("timeout").errorDescription == "Download failed: timeout")
        #expect(
            DependencyError.checksumMismatch(expected: "a", actual: "b")
                .errorDescription?.contains("Checksum mismatch") == true
        )
        #expect(DependencyError.installFailed("boom").errorDescription == "Install failed: boom")
        #expect(
            DependencyError.noPkgAsset.errorDescription
                == "No installer package found in the latest FUSE-T release."
        )
        #expect(
            DependencyError.notManagedBinary.errorDescription
                == "Updates are only supported for the rclone binary managed by OpenMount (in Application Support)."
        )
    }

    @MainActor
    @Test func stateIsOKOnlyForTheOKCase() {
        #expect(DependencyManager.State.ok(path: "/x", version: "1").isOK)
        #expect(!DependencyManager.State.missing.isOK)
        #expect(!DependencyManager.State.checking.isOK)
        #expect(!DependencyManager.State.installing(step: "s").isOK)
        #expect(!DependencyManager.State.failed("f").isOK)
    }

    @MainActor
    @Test func initExposesManagedBinDirectoryAndStartsChecking() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let manager = makeManager(fx)
        #expect(manager.managedBinDirectory.path == fx.root.appendingPathComponent("bin").path)
        #expect(manager.rcloneState == .checking)
        #expect(manager.fuseTState == .missing)
        #expect(manager.macFuseState == .missing)
        #expect(manager.rcloneURL == nil)
        #expect(manager.anyFuseAvailable == false)
    }

    // MARK: - Detection

    @MainActor
    @Test func refreshFindsThePreferredRcloneAndVersionsIt() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let manager = makeManager(fx)
        let fake = fx.fakeRclone(stdout: ["rclone v9.9.9"])

        await manager.refresh(preferredRclonePath: fake.path)

        #expect(manager.rcloneState == .ok(path: fake.path, version: "9.9.9"))
        #expect(manager.rcloneURL?.path == fake.path)
        #expect(manager.rcloneState.isOK)
        // FUSE presence reflects the real machine; the states must be
        // consistent with whatever was detected.
        #expect(manager.anyFuseAvailable == (manager.fuseTState.isOK || manager.macFuseState.isOK))
        if case .ok = manager.fuseTState {} else if case .missing = manager.fuseTState {} else {
            Issue.record("unexpected fuseTState \(manager.fuseTState)")
        }
        if case .ok = manager.macFuseState {} else if case .missing = manager.macFuseState {} else {
            Issue.record("unexpected macFuseState \(manager.macFuseState)")
        }
    }

    @MainActor
    @Test func refreshFindsTheManagedBinRcloneBeforeSystemPaths() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let manager = makeManager(fx)
        let managed = writeExec(fx, "bin/rclone", "#!/bin/bash\necho \"rclone v7.7.7\"")

        await manager.refresh()

        #expect(manager.rcloneState == .ok(path: managed.path, version: "7.7.7"))
    }

    @MainActor
    @Test func locateRclonePrefersThePreferredCandidateAndExpandsTilde() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let preferred = fx.fakeRclone()
        let url = await DependencyManager.locateRclone(
            managedBin: fx.root.appendingPathComponent("bin"),
            preferred: preferred.path
        )
        #expect(url?.path == preferred.path)

        // Empty preferred falls through to the managed bin candidate.
        writeExec(fx, "bin/rclone", "#!/bin/bash\nexit 0")
        let fromManaged = await DependencyManager.locateRclone(
            managedBin: fx.root.appendingPathComponent("bin"),
            preferred: ""
        )
        #expect(fromManaged?.path == fx.root.appendingPathComponent("bin/rclone").path)
    }

    @MainActor
    @Test func locateBrewFollowsTheInjectedSearchPaths() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let missing = makeManager(fx)
        #expect(missing.locateBrew() == nil)

        let found = makeManager(fx, scripts: ["brew": "#!/bin/bash\nexit 0"])
        #expect(found.locateBrew()?.path == fx.root.appendingPathComponent("fake-bin/brew").path)
    }

    // MARK: - Homebrew install

    @MainActor
    @Test func installRcloneViaHomebrewWithoutBrewThrowsBrewNotFound() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let manager = makeManager(fx)
        do {
            try await manager.installRcloneViaHomebrew()
            Issue.record("expected brewNotFound")
        } catch {
            #expect(error.localizedDescription.contains("Homebrew was not found"))
        }
        // The failure also lands in the state machine so the menu bar
        // failed-banner can surface it (was a UX gap found by the
        // coverage program).
        if case .failed(let message) = manager.rcloneState {
            #expect(message.contains("Homebrew was not found"))
        } else {
            Issue.record("expected the failed state after a missing brew")
        }
    }

    @MainActor
    @Test func installRcloneViaHomebrewSucceedsAndRefreshes() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let brew = """
        #!/bin/bash
        echo "brew $@" >> "\(fx.root.path)/brew-calls.log"
        echo "Pouring rclone"
        exit 0
        """
        let manager = makeManager(fx, scripts: ["brew": brew])
        writeExec(fx, "bin/rclone", "#!/bin/bash\necho \"rclone v9.9.9\"")

        try await manager.installRcloneViaHomebrew()

        #expect(manager.rcloneState == .ok(
            path: fx.root.appendingPathComponent("bin/rclone").path,
            version: "9.9.9"
        ))
        let calls = readLines(fx.root.appendingPathComponent("brew-calls.log"))
        #expect(calls.contains { $0.contains("install rclone") })
    }

    @MainActor
    @Test func installRcloneViaHomebrewFailureFailsTheState() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let brew = """
        #!/bin/bash
        echo "brew $@" >> "\(fx.root.path)/brew-calls.log"
        echo "brew exploded" >&2
        exit 1
        """
        let manager = makeManager(fx, scripts: ["brew": brew])
        writeExec(fx, "bin/rclone", "#!/bin/bash\necho \"rclone v9.9.9\"")

        do {
            try await manager.installRcloneViaHomebrew()
            Issue.record("expected an install failure")
        } catch {
            #expect(error.localizedDescription.contains("brew exploded"))
        }
        #expect(manager.rcloneState == .failed("Install failed: brew exploded"))
    }

    // MARK: - Direct download (all stubbed-URL steps in one test:
    // the URLs are hardcoded constants in the service, so parallel
    // tests stubbing them separately would collide).

    @MainActor
    @Test func installRcloneViaDownloadCoversEveryEndpointOutcome() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let versionPrefix = "https://downloads.rclone.org/version.txt"
        let base = "https://downloads.rclone.org/v9.9.9"
        let armZip = base + "/rclone-v9.9.9-osx-arm64.zip"
        let amdZip = base + "/rclone-v9.9.9-osx-amd64.zip"
        let md5Sums = base + "/MD5SUMS"
        defer {
            URLProtocolStub.removeResponse(for: versionPrefix)
            URLProtocolStub.removeResponse(for: armZip)
            URLProtocolStub.removeResponse(for: amdZip)
            URLProtocolStub.removeResponse(for: md5Sums)
            URLProtocolStub.clearRequests(prefix: "https://downloads.rclone.org/")
        }

        let zipBody = "om-test-zip-bytes"
        let md5 = Insecure.MD5.hash(data: Data(zipBody.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let xattr = """
        #!/bin/bash
        echo "xattr $@" >> "\(fx.root.path)/xattr-calls.log"
        exit 0
        """

        func stubEndpoints(version: String? = "rclone v9.9.9\n", zipStatus: Int = 200, md5Body: String) {
            // Only set/replace the download endpoints: never a global
            // clear, parallel suites may hold their own stubs.
            if let version {
                URLProtocolStub.setResponse((200, version), for: versionPrefix)
            }
            URLProtocolStub.setResponse((zipStatus, zipBody), for: armZip)
            URLProtocolStub.setResponse((zipStatus, zipBody), for: amdZip)
            URLProtocolStub.setResponse((200, md5Body), for: md5Sums)
        }

        // a) version.txt with an unexpected prefix.
        var manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        stubEndpoints(version: "garbage release", md5Body: "\(md5)  rclone-v9.9.9-osx-arm64.zip")
        do {
            try await manager.installRcloneViaDownload()
            Issue.record("expected a version parse failure")
        } catch {
            #expect(error.localizedDescription.contains("unexpected version response"))
        }

        // b) version.txt transport error (no stub at all).
        manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        URLProtocolStub.removeResponse(for: versionPrefix)
        do {
            try await manager.installRcloneViaDownload()
            Issue.record("expected a transport failure")
        } catch {
            #expect(manager.rcloneState.isOK == false)
            if case .failed = manager.rcloneState {} else {
                Issue.record("expected a failed rclone state")
            }
        }

        // c) zip download answers HTTP 500.
        manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        stubEndpoints(zipStatus: 500, md5Body: "\(md5)  rclone-v9.9.9-osx-arm64.zip")
        do {
            try await manager.installRcloneViaDownload()
            Issue.record("expected a download failure")
        } catch {
            #expect(error.localizedDescription.contains("Download failed"))
            #expect(error.localizedDescription.contains("HTTP error fetching"))
        }

        // d) published checksum does not match the payload.
        manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        stubEndpoints(md5Body: "deadbeef  rclone-v9.9.9-osx-arm64.zip")
        do {
            try await manager.installRcloneViaDownload()
            Issue.record("expected a checksum mismatch")
        } catch {
            #expect(error.localizedDescription.contains("Checksum mismatch"))
        }
        #expect(!FileManager.default.fileExists(atPath: fx.root.appendingPathComponent("bin/rclone").path))

        // e) MD5SUMS without an entry for the archive: verification is
        // skipped, the install completes.
        manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        stubEndpoints(md5Body: "somehash  some-other-file.zip")
        try await manager.installRcloneViaDownload()
        #expect(manager.rcloneState == .ok(
            path: fx.root.appendingPathComponent("bin/rclone").path,
            version: "9.9.9"
        ))
        let xattrCalls = readLines(fx.root.appendingPathComponent("xattr-calls.log"))
        #expect(xattrCalls.contains { $0.contains("com.apple.quarantine") })
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("bin/rclone"))

        // f) happy path with a matching checksum.
        manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
            "xattr": xattr,
        ])
        stubEndpoints(md5Body: "\(md5)  rclone-v9.9.9-osx-arm64.zip\n\(md5)  rclone-v9.9.9-osx-amd64.zip")
        try await manager.installRcloneViaDownload()
        #expect(manager.rcloneState == .ok(
            path: fx.root.appendingPathComponent("bin/rclone").path,
            version: "9.9.9"
        ))
        let attrs = try FileManager.default.attributesOfItem(
            atPath: fx.root.appendingPathComponent("bin/rclone").path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uintValue == 0o755)
    }

    // MARK: - extractRcloneBinary

    @MainActor
    @Test func extractRcloneBinaryRejectsBrokenArchives() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let destination = fx.root.appendingPathComponent("dest-bin")

        // unzip itself fails.
        let failing = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64", exitCode: 1, stderr: "bad zip"),
        ])
        do {
            _ = try await failing.extractRcloneBinary(zipData: Data("x".utf8), into: destination)
            Issue.record("expected an unzip failure")
        } catch {
            #expect(error.localizedDescription.contains("unzip failed"))
            #expect(error.localizedDescription.contains("bad zip"))
        }

        // unzip succeeds but produces no rclone-v folder.
        let noFolder = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "unrelated"),
        ])
        do {
            _ = try await noFolder.extractRcloneBinary(zipData: Data("x".utf8), into: destination)
            Issue.record("expected a missing-binary failure")
        } catch {
            #expect(error.localizedDescription.contains("rclone binary not found"))
        }
    }

    @MainActor
    @Test func extractRcloneBinaryReplacesAnExistingManagedBinary() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let destination = fx.root.appendingPathComponent("dest-bin")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try "old binary".write(to: destination.appendingPathComponent("rclone"), atomically: true, encoding: .utf8)

        let manager = makeManager(fx, scripts: [
            "unzip": unzipScript(fx, folder: "rclone-v9.9.9-osx-arm64"),
        ])
        let target = try await manager.extractRcloneBinary(zipData: Data("x".utf8), into: destination)
        #expect(target.path == destination.appendingPathComponent("rclone").path)
        let installed = try String(contentsOf: target, encoding: .utf8)
        #expect(installed.contains("rclone v9.9.9"))
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uintValue == 0o755)
    }

    // MARK: - Managed selfupdate

    @MainActor
    @Test func updateManagedRcloneRequiresAManagedBinary() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let manager = makeManager(fx)

        // No binary located at all.
        do {
            try await manager.updateManagedRclone()
            Issue.record("expected notManagedBinary")
        } catch {
            #expect(error.localizedDescription.contains("only supported for the rclone binary managed"))
        }

        // A binary exists but lives outside the managed bin directory.
        let elsewhere = fx.fakeRclone(stdout: ["rclone v9.9.9"])
        await manager.refresh(preferredRclonePath: elsewhere.path)
        do {
            try await manager.updateManagedRclone()
            Issue.record("expected notManagedBinary for an unmanaged path")
        } catch {
            #expect(error.localizedDescription.contains("only supported for the rclone binary managed"))
        }
    }

    @MainActor
    @Test func updateManagedRcloneRunsSelfupdateAndRefreshes() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        if [ -f "\(fx.root.path)/fail-mode" ]; then
          echo "selfupdate exploded" >&2
          exit 1
        fi
        echo "rclone v9.9.6"
        exit 0
        """
        let managed = writeExec(fx, "bin/rclone", script)
        let manager = makeManager(fx)
        // Plain refresh: the binary is found through the managed bin
        // candidate, exactly like production, so rcloneURL's URL is
        // constructed the same way the service compares it.
        await manager.refresh()
        #expect(manager.rcloneURL?.path == managed.path)

        try await manager.updateManagedRclone()
        #expect(manager.rcloneState == .ok(path: managed.path, version: "9.9.6"))
        #expect(readLines(fx.root.appendingPathComponent("rclone-calls.log"))
            .contains { $0.contains("selfupdate") })

        try? "".write(to: fx.root.appendingPathComponent("fail-mode"), atomically: true, encoding: .utf8)
        do {
            try await manager.updateManagedRclone()
            Issue.record("expected a selfupdate failure")
        } catch {
            #expect(error.localizedDescription.contains("selfupdate exploded"))
        }
        #expect(manager.rcloneState == .failed("Install failed: selfupdate exploded"))
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("fail-mode"))
    }

    // MARK: - FUSE-T (all stubbed-URL steps in one test for the same
    // collision reason as the download test above).

    @MainActor
    @Test func fuseTPipelineCoversEveryEndpointOutcome() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let releaseURL = "https://api.github.com/repos/macos-fuse-t/fuse-t/releases/latest"
        let pkgURL = "https://downloads.om-stub.invalid/fuse-t-9.9.9.pkg"
        defer {
            URLProtocolStub.removeResponse(for: releaseURL)
            URLProtocolStub.removeResponse(for: pkgURL)
            URLProtocolStub.clearRequests(prefix: releaseURL)
            URLProtocolStub.clearRequests(prefix: "https://downloads.om-stub.invalid/")
        }

        let osascript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/osascript-calls.log"
        if [ -f "\(fx.root.path)/osa-fail" ]; then
          echo "User canceled" >&2
          exit 1
        fi
        exit 0
        """

        // a) happy path: release JSON, pkg download, privileged install.
        var manager = makeManager(fx, scripts: ["osascript": osascript])
        URLProtocolStub.setResponse(
            (200, #"{"assets":[{"name":"fuse-t-9.9.9.pkg","browser_download_url":"\#(pkgURL)"}]}"#),
            for: releaseURL
        )
        URLProtocolStub.setResponse((200, "pkg bytes"), for: pkgURL)
        let url = try await manager.latestFuseTPkgURL()
        #expect(url.absoluteString == pkgURL)
        try await manager.installFuseT()
        let osaCalls = readLines(fx.root.appendingPathComponent("osascript-calls.log"))
        #expect(osaCalls.contains { $0.contains("installer -pkg") })

        // b) release without a .pkg asset.
        URLProtocolStub.setResponse(
            (200, #"{"assets":[{"name":"readme.txt","browser_download_url":"https://x/readme.txt"}]}"#),
            for: releaseURL
        )
        do {
            _ = try await manager.latestFuseTPkgURL()
            Issue.record("expected noPkgAsset")
        } catch {
            #expect(error.localizedDescription.contains("No installer package"))
        }

        // c) release asset with an unparseable download URL.
        URLProtocolStub.setResponse(
            (200, #"{"assets":[{"name":"x.pkg","browser_download_url":""}]}"#),
            for: releaseURL
        )
        do {
            _ = try await manager.latestFuseTPkgURL()
            Issue.record("expected an invalid download URL failure")
        } catch {
            #expect(error.localizedDescription.contains("invalid download URL"))
        }

        // d) release payload that does not decode.
        URLProtocolStub.setResponse((200, "definitely not release json"), for: releaseURL)
        do {
            _ = try await manager.latestFuseTPkgURL()
            Issue.record("expected a decode failure")
        } catch {
            #expect(error is DecodingError)
        }

        // e) pkg download answers HTTP 500.
        manager = makeManager(fx, scripts: ["osascript": osascript])
        URLProtocolStub.setResponse(
            (200, #"{"assets":[{"name":"fuse-t-9.9.9.pkg","browser_download_url":"\#(pkgURL)"}]}"#),
            for: releaseURL
        )
        URLProtocolStub.setResponse((500, "nope"), for: pkgURL)
        do {
            try await manager.installFuseT()
            Issue.record("expected a pkg download failure")
        } catch {
            #expect(error.localizedDescription.contains("Download failed"))
        }
        #expect(manager.fuseTState == .failed("Download failed: HTTP error fetching fuse-t-9.9.9.pkg"))

        // f) the privileged installer is cancelled by the user.
        try? "".write(to: fx.root.appendingPathComponent("osa-fail"), atomically: true, encoding: .utf8)
        URLProtocolStub.setResponse((200, "pkg bytes"), for: pkgURL)
        do {
            try await manager.installFuseT()
            Issue.record("expected an installer cancellation")
        } catch {
            #expect(error.localizedDescription.lowercased().contains("cancel"))
        }
        #expect(manager.fuseTState == .failed("Administrator authorization was cancelled."))
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("osa-fail"))
    }

    @MainActor
    @Test func refreshReportsMissingWhenNoSearchLocationHasRclone() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The fake table searches only inside the temp root with an empty
        // PATH, and no rclone executable is placed anywhere it looks.
        let manager = DependencyManager(directory: fx.root, binaries: fx.fakeBinaries([:]))
        await manager.refresh()
        #expect(manager.rcloneState == .missing)
        #expect(manager.rcloneURL == nil)
    }
}
