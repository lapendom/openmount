// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// RcloneService against fake binaries and stubbed HTTP: real process
/// spawning end to end, remote CRUD, mount lifecycle, unmount escalation,
/// mount table reads, orphan pid matching, and the RC JSON client.
@Suite
struct RcloneServiceMoreTests {

    // MARK: - Helpers

    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
        }
        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    private func readLines(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Writes an executable script anywhere under the fixture root.
    @discardableResult
    private func writeExec(_ fx: Fixtures, _ name: String, _ body: String) -> URL {
        let url = fx.root.appendingPathComponent(name)
        try? body.data(using: .utf8)?.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @MainActor
    private func makeService(
        _ fx: Fixtures,
        rcloneScript: String? = nil
    ) -> (RcloneService, URL) {
        let binaries: SystemBinaries
        let rcloneURL: URL
        if let rcloneScript {
            binaries = fx.fakeBinaries(["rclone": rcloneScript])
            rcloneURL = fx.root.appendingPathComponent("fake-bin/rclone")
        } else {
            binaries = fx.fakeBinaries([:])
            rcloneURL = fx.fakeRclone()
        }
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries,
            configWriter: fx.writeFakeConfiguration
        )
        return (service, rcloneURL)
    }

    /// Drive mounted at a path inside the fixture root (never /Volumes).
    private func makeDrive(_ fx: Fixtures) -> CloudDrive {
        CloudDrive(
            name: "Test Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Test Drive").path
        )
    }

    // MARK: - Credentials

    @Test func randomCredentialsDifferAndAreHex() {
        let a = RCCredentials.random()
        let b = RCCredentials.random()
        #expect(a != b)
        #expect(a.user.count == 32)
        #expect(a.password.count == 32)
        for char in a.user + b.password {
            #expect(char.isHexDigit)
        }
    }

    // MARK: - RcloneError

    @Test func errorDescriptionsCoverEveryCase() {
        #expect(
            RcloneError.binaryMissing.errorDescription
                == "rclone is not installed. Open Settings to install or locate it."
        )
        let writeFailed = RcloneError.configWriteFailed(remote: "work", output: "noise\nreal cause").errorDescription ?? ""
        #expect(writeFailed.contains("work"))
        #expect(writeFailed.contains("real cause"))
        let connectionFailed = RcloneError.connectionFailed(remote: "gdrive", output: "boom").errorDescription ?? ""
        #expect(connectionFailed.contains("Connection test failed"))
        #expect(connectionFailed.contains("boom"))
        #expect(
            RcloneError.mountProcessDied(output: "").errorDescription
                == "rclone exited before the mount completed."
        )
        #expect(
            RcloneError.mountProcessDied(output: "one\ntwo").errorDescription == "Mount failed: one\ntwo"
        )
        #expect(
            RcloneError.mountTimeout(path: "/somewhere").errorDescription
                == "Timed out waiting for the mount to appear at /somewhere."
        )
        #expect(RcloneError.unexpectedMountState("odd state").errorDescription == "odd state")
        #expect(RcloneError.rcTransport("port closed").errorDescription == "port closed")
    }

    @Test func tailKeepsOnlyTheLastLines() {
        #expect(RcloneError.tail(of: "1\n2\n3\n4", lines: 2) == "3\n4")
        #expect(RcloneError.tail(of: "", lines: 2) == "")
    }

    // MARK: - RcloneRCClient (stubbed HTTP)

    private func makeClient(port: Int?) -> RcloneRCClient? {
        RcloneRCClient(
            port: port,
            credentials: RCCredentials(user: "rc-user", password: "rc-pass"),
            session: StubbedSession.make()
        )
    }

    @Test func rcClientNilPortInitFails() {
        #expect(makeClient(port: nil) == nil)
        #expect(makeClient(port: 4242) != nil)
    }

    @Test func rcClientStatsHappyPath() async {
        let prefix = "http://127.0.0.1:4242"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":42,"uploadsInProgress":1,"uploadsQueued":2},"inUse":3}"#),
            for: prefix + "/vfs/stats"
        )
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }

        let client = makeClient(port: 4242)!
        #expect(client.baseURL.absoluteString == prefix)
        let stats = await client.stats()
        #expect(stats?.diskCache?.bytesUsed == 42)
        #expect(stats?.diskCache?.uploadsInProgress == 1)
        #expect(stats?.diskCache?.uploadsQueued == 2)
        #expect(stats?.inUse == 3)
    }

    // MARK: - VFSStats pendingUploads (safe-unmount drain input)

    @Test(arguments: [
        (queued: nil, inProgress: nil, expected: nil),
        (queued: 2, inProgress: nil, expected: 2),
        (queued: nil, inProgress: 1, expected: 1),
        (queued: 2, inProgress: 1, expected: 3),
        (queued: Int.max, inProgress: 1, expected: nil),
        (queued: Int.min, inProgress: -1, expected: nil),
    ])
    func pendingUploadsSumsTheWritebackQueue(queued: Int?, inProgress: Int?, expected: Int?) {
        let stats = VFSStats(
            diskCache: .init(bytesUsed: 0, uploadsInProgress: inProgress, uploadsQueued: queued),
            inUse: nil
        )
        // Overflowing or absent fields read as "unknown" (nil), so the
        // unmount drain fails open instead of trapping on hostile stats.
        #expect(stats.pendingUploads == expected)
    }

    @Test func pendingUploadsIsUnknownWithoutDiskCacheStats() {
        #expect(VFSStats(diskCache: nil, inUse: nil).pendingUploads == nil)
    }

    @Test func rcClientNon2xxSurfacesAsTransportError() async {
        let prefix = "http://127.0.0.1:4243"
        URLProtocolStub.setResponse((503, "{}"), for: prefix + "/vfs/stats")
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }

        let client = makeClient(port: 4243)!
        // data(for:) hands back non-2xx responses; post maps them to
        // rcTransport with the status in the message.
        do {
            let _: VFSStats = try await client.post("vfs/stats", as: VFSStats.self)
            Issue.record("expected a transport error")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 503"))
        }
        #expect(await client.stats() == nil)
    }

    @Test func rcClientPostThrowsOnUndecodableBody() async {
        let prefix = "http://127.0.0.1:4245"
        URLProtocolStub.setResponse((200, "this is not json"), for: prefix + "/vfs/stats")
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }

        do {
            let _: VFSStats = try await makeClient(port: 4245)!.post("vfs/stats", as: VFSStats.self)
            Issue.record("expected a decode error")
        } catch {
            #expect(error.localizedDescription.contains("Unreadable response"))
        }
    }

    /// Replies with a NON-HTTP URLResponse to hit the invalid-response
    /// guard that a plain HTTP stub can never trigger.
    private final class NonHTTPURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = URLResponse(
                url: request.url ?? URL(string: "http://stub")!,
                mimeType: nil,
                expectedContentLength: 0,
                textEncodingName: nil
            )
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test func rcClientSurfacesInvalidNonHTTPResponse() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NonHTTPURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = RcloneRCClient(
            port: 4246,
            credentials: RCCredentials(user: "u", password: "p"),
            session: session
        )
        let stats = await client?.stats()
        #expect(stats == nil)
    }

    @Test func rcClientRefreshDirectorySendsBodyAndChecksResult() async throws {
        let recorded = LockedArray<(endpoint: String, body: [String: String])>()
        let prefix = "http://127.0.0.1:4249"
        RecordingURLProtocol.setHandler(forPrefix: prefix) { request, data in
            let endpoint = request.url?.path ?? ""
            let decoded = (data.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }) ?? [:]
            recorded.append((endpoint, decoded))
            let dir = decoded["dir"] ?? ""
            if dir == "missing" {
                return (200, #"{"result":{"missing":"directory not found"}}"#)
            }
            if dir == "empty-map" {
                return (200, #"{"result":{}}"#)
            }
            let escaped = dir.replacingOccurrences(of: "\"", with: "\\\"")
            return (200, #"{"result":{"\#(escaped)":"OK"}}"#)
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: prefix) }

        let client = RcloneRCClient(
            port: 4249,
            credentials: RCCredentials(user: "rc-user", password: "rc-pass"),
            session: RecordingURLProtocol.session()
        )!

        try await client.refreshDirectory("Photos/2026")
        try await client.refreshDirectory("")
        let entries = recorded.snapshot()
        #expect(entries.count == 2)
        #expect(entries[0].endpoint == "/vfs/refresh")
        #expect(entries[0].body == ["dir": "Photos/2026"])
        #expect(entries[1].endpoint == "/vfs/refresh")
        #expect(entries[1].body.isEmpty)

        do {
            try await client.refreshDirectory("missing")
            Issue.record("expected per-directory error to throw")
        } catch let error as RcloneError {
            #expect(error.errorDescription == "directory not found")
        }

        do {
            try await client.refreshDirectory("empty-map")
            Issue.record("expected missing result key to throw")
        } catch let error as RcloneError {
            #expect(error.errorDescription == "rclone did not return a refresh result for this folder.")
        }
    }

    @Test func rcClientQuitSwallowsTransportFailures() async {
        let quitPrefix = "http://127.0.0.1:4248"
        URLProtocolStub.setResponse((500, "nope"), for: quitPrefix + "/core/quit")
        defer { URLProtocolStub.removeResponse(for: quitPrefix + "/core/quit") }

        await makeClient(port: 4248)!.quit()
        // The endpoint was actually hit (the failure is swallowed, not
        // skipped).
        #expect(URLProtocolStub.requestedURLs.contains { $0.hasPrefix(quitPrefix) })
    }

    @MainActor
    @Test func startMountTimesOutWhenTheNFSServerNeverAnnounces() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let logFile = fx.root.appendingPathComponent("mount.log")
        // Serves nothing, stays alive: the port wait must fail bounded.
        let script = """
        #!/bin/bash
        case "$*" in
          *"--log-file"*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 INFO : serving, never announcing" >> "$log"
            exec sleep 30
            ;;
        esac
        exit 0
        """
        let binaries = fx.fakeBinaries([
            "rclone-mount": script,
            "mount": "#!/bin/bash\nexit 0",
            "mount_nfs": "#!/bin/bash\nexit 0",
        ])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-mount"))

        do {
            _ = try await service.startMount(
                drive: drive,
                backend: .nfs,
                rc: RCCredentials(user: "u", password: "p"),
                logFile: logFile,
                nfsPortTimeout: 0.5
            ) { _ in }
            Issue.record("expected the NFS-port timeout")
        } catch let error as RcloneError {
            #expect(error.localizedDescription.contains("did not start its NFS server"))
        }
    }

    // MARK: - Binary resolution

    @MainActor
    @Test func initCreatesIsolatedConfigFileMode600() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let config = fx.root.appendingPathComponent("rclone.conf")
        #expect(!FileManager.default.fileExists(atPath: config.path))

        _ = RcloneService(configURL: config, binaries: .live)

        #expect(FileManager.default.fileExists(atPath: config.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: config.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uintValue == 0o600)
    }

    @MainActor
    @Test func updateBinaryProbesVersionClearsOnNilAndRequiresBinary() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (service, _) = makeService(fx)
        #expect(service.binaryURL == nil)
        #expect(service.binaryVersion == nil)

        do {
            _ = try service.requireBinary()
            Issue.record("expected binaryMissing without a binary")
        } catch {
            #expect(error.localizedDescription.contains("not installed"))
        }

        await service.updateBinary(fx.fakeRclone(stdout: [
            "rclone v9.9.9  ",
            "NOTICE: Serving remote control on http://127.0.0.1:4242/",
        ]))
        #expect(service.binaryURL == fx.root.appendingPathComponent("fake-rclone"))
        #expect(service.binaryVersion == "9.9.9")
        let required = try? service.requireBinary()
        #expect(required?.path == fx.root.appendingPathComponent("fake-rclone").path)

        await service.updateBinary(nil)
        #expect(service.binaryURL == nil)
        #expect(service.binaryVersion == nil)
    }

    @Test func probeVersionHandlesAllShapes() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let good = fx.fakeRclone(stdout: ["rclone v1.2.3", "go/version line"])
        #expect(await RcloneService.probeVersion(at: good) == "1.2.3")

        let noMarker = fx.fakeRclone(stdout: ["NOTICE: nothing useful"])
        #expect(await RcloneService.probeVersion(at: noMarker) == nil)

        let failing = fx.fakeRclone(stdout: ["rclone v9.9.9"], exitCode: 1)
        #expect(await RcloneService.probeVersion(at: failing) == nil)
    }

    // MARK: - Remote CRUD (real fake-rclone processes)

    @Test func configurationRequestPreservesParameterValues() throws {
        let parameters = ["host": "127.0.0.1", "port": "2222", "pass": "a b=\"c", "key_file": "/tmp/with spaces"]
        let create = RcloneConfigRequest(name: "test", type: "sftp", parameters: parameters, opt: .init(obscure: true))
        let encode = try JSONEncoder().encode(create)
        let json = try #require(JSONSerialization.jsonObject(with: encode) as? [String: Any])
        #expect(create.endpoint == "config/create")
        #expect(json["name"] as? String == "test")
        #expect(json["type"] as? String == "sftp")
        #expect(json["parameters"] as? [String: String] == parameters)
        #expect(json["opt"] as? [String: Bool] == ["obscure": true, "nonInteractive": true, "noOutput": true])

        let update = RcloneConfigRequest(name: "test", type: nil, parameters: parameters, opt: .init(obscure: false))
        let updateJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(update)) as? [String: Any])
        #expect(update.endpoint == "config/update")
        #expect(updateJSON["type"] == nil)
        #expect((updateJSON["opt"] as? [String: Bool])?["obscure"] == false)
    }

    @MainActor
    @Test func configurationWriterUsesAnAuthenticatedJSONRequestAndPropagatesHTTPFailure() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let stubPrefix = "http://127.0.0.1:63942"
        let config = fx.root.appendingPathComponent("rclone.conf")
        let binaries = fx.fakeBinaries(["rclone": """
        #!/bin/bash
        if [[ "$1" == 'version' ]]; then
            echo 'rclone v1.76.0'
            exit 0
        fi
        test "$1" = '--config' && test "$2" = "\(config.path)" && test "$3" = 'rcd' || exit 1
        test -n "$RCLONE_RC_USER" && test -n "$RCLONE_RC_PASS" || exit 1
        /bin/sleep 0.15
        printf '%s\n' 'NOTICE: Serving remote control on \(stubPrefix)/' >&2
        exec /bin/sleep 15
        """])
        let session = RecordingURLProtocol.session()
        defer { session.finishTasksAndInvalidate() }
        // rclone's RC error responses carry {"error": "..."}; the
        // transport must surface it alongside the status code.
        let rejection = "config value invalid for key: port"
        RecordingURLProtocol.setHandler(forPrefix: stubPrefix) { request, data in
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            #expect(object?["name"] as? String == "isolated")
            #expect(object?["parameters"] as? [String: String] == ["port": "2222", "user": "fixture"])
            let body = "{\"error\":\"\(rejection)\"}"
            return request.url?.path == "/config/create" ? (200, "{}") : (422, body)
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: stubPrefix) }

        let service = RcloneService(configURL: config, binaries: binaries, configurationSession: session)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        let parameters = ["port": "2222", "user": "fixture"]
        try await service.configCreate(name: "isolated", type: "sftp", parameters: parameters, obscure: true)

        do {
            try await service.configUpdate(name: "isolated", parameters: parameters)
            Issue.record("Expected an HTTP failure from config/update")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 422 for config/update"))
            #expect(error.localizedDescription.contains(rejection))
        }
    }

    @MainActor
    @Test func configurationWriterHidesErrorBodiesThatFailRedaction() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let config = fx.root.appendingPathComponent("rclone.conf")
        let stubPrefix = "http://127.0.0.1:64913"
        let binaries = fx.fakeBinaries(["rclone": """
        #!/bin/bash
        test -n "$RCLONE_RC_USER" && test -n "$RCLONE_RC_PASS" || exit 1
        /bin/sleep 0.15
        printf '%s\n' 'NOTICE: Serving remote control on \(stubPrefix)/' >&2
        exec /bin/sleep 15
        """])
        let session = RecordingURLProtocol.session()
        defer { session.finishTasksAndInvalidate() }
        // A rejection body shaped like a secret must NOT be surfaced.
        RecordingURLProtocol.setHandler(forPrefix: stubPrefix) { _, _ in
            (422, "{\"error\":\"password=hunter2 rejected\"}")
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: stubPrefix) }

        let service = RcloneService(configURL: config, binaries: binaries, configurationSession: session)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        do {
            try await service.configCreate(name: "leaky", type: "sftp", parameters: ["host": "h"], obscure: true)
            Issue.record("Expected an HTTP failure from config/create")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 422 for config/create"))
            #expect(!error.localizedDescription.contains("hunter2"))
        }
    }

    @MainActor
    @Test func configurationWriterReportsAnEarlyProcessExit() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries(["rclone": """
        #!/bin/bash
        if [[ "$1" == 'version' ]]; then
            echo 'rclone v1.76.0'
            exit 0
        fi
        echo 'CRITICAL: fixture cannot start' >&2
        /bin/sleep 0.15
        exit 2
        """])
        let binary = fx.root.appendingPathComponent("fake-bin/rclone")
        let service = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        await service.updateBinary(binary)
        do {
            try await service.configCreate(name: "isolated", type: "sftp", parameters: [:])
            Issue.record("Expected startup failure")
        } catch {
            #expect(error.localizedDescription.contains("fixture cannot start"))
        }
    }

    @MainActor
    @Test func configurationWriterToleratesASlowBootingService() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let stubPrefix = "http://127.0.0.1:63958"
        let config = fx.root.appendingPathComponent("rclone.conf")
        // Six seconds is past the old hard-coded 5 s startup deadline:
        // under CI runner load the real rcd takes just as long to reach
        // its NOTICE line, and a busy machine must not fail a config
        // write that would succeed on a quiet one.
        let binaries = fx.fakeBinaries(["rclone": """
        #!/bin/bash
        if [[ "$1" == 'version' ]]; then
            echo 'rclone v1.76.0'
            exit 0
        fi
        /bin/sleep 6
        printf '%s\n' 'NOTICE: Serving remote control on \(stubPrefix)/' >&2
        exec /bin/sleep 15
        """])
        let session = RecordingURLProtocol.session()
        defer { session.finishTasksAndInvalidate() }
        RecordingURLProtocol.setHandler(forPrefix: stubPrefix) { _, _ in (200, "{}") }
        defer { RecordingURLProtocol.removeHandler(forPrefix: stubPrefix) }

        let service = RcloneService(configURL: config, binaries: binaries, configurationSession: session)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        try await service.configCreate(name: "slowboot", type: "sftp", parameters: ["host": "h"])
    }

    @MainActor
    @Test func mountTableRetriesAProbeThatTimesOutUnderLoad() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The cold first spawn under runner load can outlive a short
        // probe budget; the retry answers immediately (marker file).
        // A transient probe failure must not read as an empty mount
        // table: isMounted would answer false for a live mount, the
        // exit watcher would skip the stale-entry cleanup, and (worst
        // case) a destructive decision would act on a table it never
        // actually read.
        let marker = fx.root.appendingPathComponent("probe-ran").path
        let binaries = fx.fakeBinaries(["mount": """
        #!/bin/bash
        if [ ! -f "\(marker)" ]; then
            touch "\(marker)"
            /bin/sleep 2
        fi
        echo 'localhost:/tmp om3-src on /private/tmp/om3-mnt (nfs, nodev, nosuid, mounted by fixture)'
        """])
        let service = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        let entries = await service.mountTableChecked(timeout: 1)
        #expect(entries?.contains { $0.mountPoint == "/private/tmp/om3-mnt" } == true)
    }

    @MainActor
    @Test func mountTableCheckedReportsUnreadableAsNilNotEmpty() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // A probe that exits non-zero produced no trustworthy table:
        // nil, never []. The tolerant mountTable() wrapper keeps []
        // for its legacy callers, but destructive callers must be
        // able to tell "read failed" from "nothing is mounted".
        let binaries = fx.fakeBinaries(["mount": """
        #!/bin/bash
        echo 'probe exploded' >&2
        exit 1
        """])
        let service = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        #expect(await service.mountTableChecked(timeout: 2) == nil)
        #expect(await service.mountTable(timeout: 2) == [])
    }

    @MainActor
    @Test func isOrphanFailsClosedWhenPSCannotRun() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // No ps script installed: the probe cannot run, and "cannot
        // verify parentage" must read as not-an-orphan, never as
        // "go ahead and kill".
        let binaries = fx.fakeBinaries([:])
        let service = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        #expect(await service.isOrphan(pid: 1) == false)
    }

    @MainActor
    @Test func configCreateWritesTheExactRequestPayloadAndSucceeds() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (service, _) = makeService(fx)
        await service.updateBinary(fx.fakeRclone())

        try await service.configCreate(
            name: "work",
            type: "drive",
            parameters: ["client_id": "abc", "region": "eu"],
            obscure: true
        )
        // The only spawn is the realistic rcd start; the payload rides
        // the RC request, never argv.
        #expect(fx.rcloneCalls() == [
            "version",
            "--config \(service.configURL.path) rcd --rc-addr 127.0.0.1:0",
        ])
        let requests = fx.configRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.name == "work")
        #expect(request.type == "drive")
        #expect(request.parameters == ["client_id": "abc", "region": "eu"])
        #expect(request.opt.obscure == true)
    }

    @MainActor
    @Test func configCreateWithoutObscureOrExtraParameters() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (service, _) = makeService(fx)
        await service.updateBinary(fx.fakeRclone())

        try await service.configCreate(name: "minimal", type: "s3", parameters: [:])
        #expect(fx.rcloneCalls() == [
            "version",
            "--config \(service.configURL.path) rcd --rc-addr 127.0.0.1:0",
        ])
        let requests = fx.configRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.name == "minimal")
        #expect(request.type == "s3")
        #expect(request.parameters.isEmpty)
        #expect(request.opt.obscure == false)
    }

    @MainActor
    @Test func configWriteFailuresThrowWithStderrTail() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"config delete"*|*" rcd "*)
            echo "write failed badly" >&2
            exit 1
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        do {
            try await service.configCreate(name: "work", type: "drive", parameters: [:])
            Issue.record("expected create failure")
        } catch {
            #expect(error.localizedDescription.contains("write failed badly"))
        }
        do {
            try await service.configDelete(name: "work")
            Issue.record("expected delete failure")
        } catch {
            #expect(error.localizedDescription.contains("write failed badly"))
        }
        do {
            try await service.configUpdate(name: "work", parameters: ["token": "t"])
            Issue.record("expected update failure")
        } catch {
            #expect(error.localizedDescription.contains("write failed badly"))
        }
    }

    @MainActor
    @Test func configUpdateWritesTheExactRequestPayload() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (service, _) = makeService(fx)
        await service.updateBinary(fx.fakeRclone())

        try await service.configUpdate(name: "work", parameters: ["token": "tok2", "aaa": "1"])
        #expect(fx.rcloneCalls().last
            == "--config \(service.configURL.path) rcd --rc-addr 127.0.0.1:0")
        let requests = fx.configRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.name == "work")
        #expect(request.type == nil)
        #expect(request.parameters == ["token": "tok2", "aaa": "1"])
        #expect(request.opt.obscure == false)
    }

    @MainActor
    @Test func configDeleteSucceeds() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (service, _) = makeService(fx)
        await service.updateBinary(fx.fakeRclone())

        try await service.configDelete(name: "old")
        #expect(fx.rcloneCalls().last == "--config \(service.configURL.path) config delete old")
    }

    @MainActor
    @Test func configDumpParsesJsonGarbageAndFailure() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"config dump"*)
            if [ -f "\(fx.root.path)/fail-mode" ]; then
              echo "dump exploded" >&2
              exit 1
            fi
            if [ -f "\(fx.root.path)/garbage-mode" ]; then
              echo "definitely not json"
              exit 0
            fi
            echo '{"gdrive":{"type":"drive"}}'
            exit 0
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let dump = try? await service.configDump()
        #expect(dump?["gdrive"]?["type"] == "drive")

        try? "".write(to: fx.root.appendingPathComponent("garbage-mode"), atomically: true, encoding: .utf8)
        let garbage = try? await service.configDump()
        #expect(garbage == [:])
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("garbage-mode"))

        try? "".write(to: fx.root.appendingPathComponent("fail-mode"), atomically: true, encoding: .utf8)
        let failed = try? await service.configDump()
        #expect(failed == [:])
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("fail-mode"))
    }

    @MainActor
    @Test func remoteExistsReflectsTheDump() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        case "$*" in
          *"config dump"*)
            if [ -f "\(fx.root.path)/empty-mode" ]; then
              echo '{}'
            else
              echo '{"gdrive":{"type":"drive"}}'
            fi
            exit 0
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        #expect(await service.remoteExists(name: "gdrive"))
        try? "".write(to: fx.root.appendingPathComponent("empty-mode"), atomically: true, encoding: .utf8)
        #expect(await service.remoteExists(name: "gdrive") == false)
    }

    @MainActor
    @Test func testConnectionSucceedsAndFailsWithStderr() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *lsd*)
            echo "2026/12/10 10:33:32 NOTICE: No host key validation is being performed" >&2
            echo "2026/12/10 10:33:32 CRITICAL: directory not found" >&2
            if [ -f "\(fx.root.path)/ok-mode" ]; then
              exit 0
            fi
            exit 1
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        try? "".write(to: fx.root.appendingPathComponent("ok-mode"), atomically: true, encoding: .utf8)
        try await service.testConnection(remote: "gdrive:")
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("ok-mode"))

        do {
            try await service.testConnection(remote: "gdrive:")
            Issue.record("expected connection failure")
        } catch {
            #expect(error.localizedDescription == "Connection test failed: CRITICAL: directory not found")
        }
    }

    @MainActor
    @Test func connectionFailureReasonFiltersUnsafeLines() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *lsd*)
            if [ -f "\(fx.root.path)/ok-mode" ]; then
              exit 0
            fi
            {
              echo "Usage: rclone lsd remote:"
              echo "Flags: -h, --help   show help"
              echo "2026/12/01 10:00:00 ERROR : directory not found"
              echo '{"access_token":"secret"}'
            } >&2
            exit 1
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let reason = await service.connectionFailureReason(remote: "gdrive:")
        #expect(reason == "2026/12/01 10:00:00 ERROR : directory not found")

        try? "".write(to: fx.root.appendingPathComponent("ok-mode"), atomically: true, encoding: .utf8)
        #expect(await service.connectionFailureReason(remote: "gdrive:") == nil)
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("ok-mode"))
    }

    @MainActor
    @Test func configUserInfoResolvesAndToleratesFailure() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *userinfo*)
            if [ -f "\(fx.root.path)/fail-mode" ]; then
              exit 1
            fi
            if [ -f "\(fx.root.path)/json-mode" ]; then
              echo '{"userEmail":"json@example.com"}'
            else
              echo "email: user@example.com"
              echo "Name: Test User"
            fi
            exit 0
            ;;
        esac
        exit 0
        """
        let (service, _) = makeService(fx, rcloneScript: script)
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let identity = await service.configUserInfo(remote: "gdrive:")
        #expect(identity?.email == "user@example.com")
        #expect(identity?.name == "Test User")
        #expect(identity?.label == "user@example.com")

        try? "".write(to: fx.root.appendingPathComponent("json-mode"), atomically: true, encoding: .utf8)
        let jsonIdentity = await service.configUserInfo(remote: "gdrive:")
        #expect(jsonIdentity?.label == "json@example.com")
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("json-mode"))

        try? "".write(to: fx.root.appendingPathComponent("fail-mode"), atomically: true, encoding: .utf8)
        #expect(await service.configUserInfo(remote: "gdrive:") == nil)
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent("fail-mode"))
    }

    // MARK: - Mount lifecycle

    @MainActor
    @Test func startMountSpawnsProcessTailsLogAndWaitsForMount() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let mountPath = drive.mountPath
        let normalized = RcloneService.normalizeMountPath(mountPath)
        let logFile = fx.root.appendingPathComponent("mount.log")
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"--log-file"*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 INFO : Mount succeeded" >> "$log"
            echo "RCUSER=$RCLONE_RC_USER" >> "$log"
            echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:53530/" >> "$log"
            exec sleep 30
            ;;
        esac
        exit 0
        """
        let binaries = fx.fakeBinaries([
            "rclone-mount": script,
            "mount": "#!/bin/bash\necho \"gdrive: on \(normalized) (nfs, nodev): mounted\"",
            "mount_nfs": "#!/bin/bash\ntouch \"\(fx.root.path)/mounted-Media\"\nexit 0",
        ])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-mount"))

        let lines = LineCollector()
        let spawn = try await service.startMount(
            drive: drive,
            backend: .nfs,
            rc: RCCredentials(user: "mountuser", password: "mountpass"),
            logFile: logFile
        ) { line in lines.append(line) }

        #expect(spawn.logFile.path == logFile.path)
        #expect(FileManager.default.fileExists(atPath: logFile.path))
        #expect(spawn.process.isRunning)

        // The mount table lists the volume, so the wait resolves quickly.
        try await service.waitForMount(
            path: mountPath,
            process: spawn.process,
            logFile: logFile,
            timeout: 5
        )

        await waitFor { lines.snapshot().contains("Mount succeeded") }
        #expect(lines.snapshot().contains { $0.contains("Mount succeeded") })
        #expect(lines.snapshot().contains { $0.contains("RCUSER=mountuser") })

        // The mount argv: the serve command + the branded mount happens
        // separately through mount_nfs.
        let calls = fx.rcloneCalls().dropFirst() // first entry is the version probe
        #expect(calls.count == 1)
        let args = calls.first ?? ""
        #expect(args.contains("serve nfs gdrive:"))
        #expect(args.contains("--addr 127.0.0.1:0"))
        #expect(args.contains("--rc --rc-addr 127.0.0.1:0"))

        spawn.process.terminate()
    }

    @MainActor
    @Test func startMountStopsTheTailWhenSpawnFails() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let logFile = fx.root.appendingPathComponent("failed-spawn.log")
        // Valid executable path (requireBinary passes) that cannot exec:
        // the shebang interpreter does not exist.
        let binaries = fx.fakeBinaries(["rclone-bad": "#!/nonexistent-om-test-interpreter\nexit 0"])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        await service.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-bad"))

        do {
            _ = try await service.startMount(
                drive: drive,
                backend: .nfs,
                rc: RCCredentials(user: "u", password: "p"),
                logFile: logFile
            ) { _ in }
            Issue.record("expected a launch failure")
        } catch {
            #expect(error.localizedDescription.contains("Could not run"))
        }
    }

    @MainActor
    @Test func waitForMountReportsProcessDeathWithLogSummary() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let logFile = fx.root.appendingPathComponent("died.log")
        let script = """
        #!/bin/bash
        log=""
        prev=""
        for a in "$@"; do
          if [ "$prev" = "--log-file" ]; then log="$a"; fi
          prev="$a"
        done
        echo "2026/12/01 10:00:00 ERROR : auth error: bad token" >> "$log"
        exit 1
        """
        let rclone = writeExec(fx, "dying-rclone", script)
        let process = try LiveProcess(program: rclone, arguments: ["--log-file", logFile.path])

        do {
            try await servicelessWaitForMount(fx, path: "/unused", process: process, logFile: logFile)
            Issue.record("expected mountProcessDied")
        } catch {
            #expect(error.localizedDescription.contains("auth error"))
            #expect(error.localizedDescription.contains("Mount failed"))
        }
    }

    /// Standalone wait against a throwaway service (no binary needed).
    @MainActor
    private func servicelessWaitForMount(
        _ fx: Fixtures,
        path: String,
        process: LiveProcess,
        logFile: URL
    ) async throws {
        let binaries = fx.fakeBinaries([:])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        try await service.waitForMount(path: path, process: process, logFile: logFile, timeout: 30)
    }

    @MainActor
    @Test func waitForMountTimesOutWithEmptyMountTable() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = writeExec(fx, "slow-rclone", "#!/bin/bash\nexec sleep 6")
        let binaries = fx.fakeBinaries(["mount": "#!/bin/bash\nexit 0"])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        let process = try LiveProcess(program: rclone, arguments: [])
        defer { process.terminate() }

        do {
            try await service.waitForMount(
                path: fx.root.appendingPathComponent("never").path,
                process: process,
                logFile: fx.root.appendingPathComponent("missing.log"),
                timeout: 1
            )
            Issue.record("expected a mount timeout")
        } catch {
            #expect(error.localizedDescription.contains("Timed out waiting for the mount to appear at"))
        }
    }

    @Test func readLogFileReturnsContentOrEmpty() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let log = fx.root.appendingPathComponent("read.log")
        try "hello log".write(to: log, atomically: true, encoding: .utf8)
        #expect(RcloneService.readLogFile(log) == "hello log")
        #expect(RcloneService.readLogFile(fx.root.appendingPathComponent("missing.log")) == "")
    }

    @Test func stripLogTimestampStripsOnlyTimestampPrefixes() {
        #expect(
            RcloneService.stripLogTimestamp("2026/12/01 09:00:01 ERROR : msg") == "ERROR : msg"
        )
        #expect(
            RcloneService.stripLogTimestamp("2026/12/01 09:00:01.123 ERROR : msg") == "ERROR : msg"
        )
        #expect(RcloneService.stripLogTimestamp("no timestamp here") == "no timestamp here")
    }

    // MARK: - Unmount + mount table

    @MainActor
    private func makeUnmountService(_ fx: Fixtures, diskutilScript: String, umountScript: String) -> RcloneService {
        let binaries = fx.fakeBinaries(["diskutil": diskutilScript, "umount": umountScript])
        return RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
    }

    @MainActor
    @Test func unmountVolumeGracefulSuccess() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Graceful").path
        let service = makeUnmountService(
            fx,
            diskutilScript: """
            #!/bin/bash
            echo "diskutil $@" >> "\(fx.root.path)/calls.log"
            echo "Unmounted fine"
            """,
            umountScript: "#!/bin/bash\nexit 1"
        )
        let output = try await service.unmountVolume(at: mountPath, force: false)
        #expect(output.contains("Unmounted fine"))
        #expect(readLines(fx.root.appendingPathComponent("calls.log"))
            == ["diskutil unmount \(mountPath)"])
    }

    @MainActor
    @Test func unmountVolumeGracefulFailureSurfacesDiskutilError() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Busy").path
        let service = makeUnmountService(
            fx,
            diskutilScript: """
            #!/bin/bash
            echo "diskutil $@" >> "\(fx.root.path)/calls.log"
            echo "busy volume" >&2
            exit 1
            """,
            umountScript: "#!/bin/bash\nexit 1"
        )
        do {
            _ = try await service.unmountVolume(at: mountPath, force: false)
            Issue.record("expected an unmount failure")
        } catch {
            #expect(error.localizedDescription.contains("Could not unmount"))
            #expect(error.localizedDescription.contains("busy volume"))
        }
        // No escalation on the graceful path.
        #expect(readLines(fx.root.appendingPathComponent("calls.log")).count == 1)
    }

    @MainActor
    @Test func unmountVolumeForceEscalatesToUmount() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Stale").path
        let normalized = RcloneService.normalizeMountPath(mountPath)
        let service = makeUnmountService(
            fx,
            diskutilScript: """
            #!/bin/bash
            echo "diskutil $@" >> "\(fx.root.path)/calls.log"
            echo "could not unmount" >&2
            exit 1
            """,
            umountScript: """
            #!/bin/bash
            echo "umount $@" >> "\(fx.root.path)/calls.log"
            echo "force unmounted"
            """)
        let output = try await service.unmountVolume(at: mountPath, force: true)
        #expect(output.contains("force unmounted"))
        let calls = readLines(fx.root.appendingPathComponent("calls.log"))
        #expect(calls.count == 2)
        #expect(calls[0] == "diskutil unmount force \(mountPath)")
        #expect(calls[1] == "umount -f \(normalized)")
    }

    @MainActor
    @Test func unmountVolumeForceEscalationFailureRethrowsOriginal() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Stuck").path
        let service = makeUnmountService(
            fx,
            diskutilScript: """
            #!/bin/bash
            echo "diskutil $@" >> "\(fx.root.path)/calls.log"
            echo "original failure" >&2
            exit 1
            """,
            umountScript: """
            #!/bin/bash
            echo "umount $@" >> "\(fx.root.path)/calls.log"
            echo "umount also failed" >&2
            exit 1
            """)
        do {
            _ = try await service.unmountVolume(at: mountPath, force: true)
            Issue.record("expected the original diskutil error")
        } catch {
            #expect(error.localizedDescription.contains("original failure"))
        }
        // The escalation was attempted before rethrowing.
        #expect(readLines(fx.root.appendingPathComponent("calls.log")).count == 2)
    }

    @MainActor
    @Test func mountTableParsesFakeMountOutput() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries(["mount": """
        #!/bin/bash
        echo "localhost:/tmp om3-src on /private/tmp/om3-mnt (nfs, nodev, nosuid, mounted by tester)"
        echo "/dev/disk1s1 on / (apfs, local, journaled)"
        """ ])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        let entries = await service.mountTable()
        #expect(entries.count == 2)
        #expect(entries[0] == MountEntry(
            source: "localhost:/tmp om3-src",
            mountPoint: "/private/tmp/om3-mnt",
            fileSystem: "nfs"
        ))
        #expect(entries[1] == MountEntry(source: "/dev/disk1s1", mountPoint: "/", fileSystem: "apfs"))
    }

    @MainActor
    @Test func isMountedChecksNormalizedPathThenGivesUp() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Mounted").path
        let normalized = RcloneService.normalizeMountPath(mountPath)
        let binaries = fx.fakeBinaries([
            "mount": "#!/bin/bash\necho \"gdrive: on \(normalized) (nfs): mounted\"",
        ])
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        #expect(await service.isMounted(path: mountPath))
        #expect(await service.isMounted(path: fx.root.appendingPathComponent("NotThere").path) == false)
    }

    // MARK: - Orphan pid matching

    @MainActor
    @Test func findRclonePidsReturnEmptyWhenPgrepCannotLaunch() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let binaries = fx.fakeBinaries(["pgrep": "#!/bin/bash\nexit 0"])
        // Make pgrep non-executable so Shell.run throws launchFailed.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: fx.root.appendingPathComponent("fake-bin/pgrep").path
        )
        let service = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        #expect(await service.findRclonePids(drive: drive) == [])
    }

    @MainActor
    @Test func findRclonePidsMatchSignatureAndConfig() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let configPath = fx.root.appendingPathComponent("rclone.conf").path
        let fakeRclonePath = fx.root.appendingPathComponent("fake-rclone").path
        let logToken = RcloneService.processSignature(drive: drive)
        let binaries = fx.fakeBinaries(["pgrep": """
        #!/bin/bash
        echo "4000001 \(fakeRclonePath) --config \(configPath) serve nfs \(drive.mountedRemote) --log-file \(fx.root.path)/logs/\(logToken) --addr 127.0.0.1:0"
        echo "4000002 \(fakeRclonePath) --config /elsewhere/rclone.conf serve nfs \(drive.mountedRemote) --log-file \(fx.root.path)/logs/\(logToken)"
        echo "4000003 \(fakeRclonePath) --config \(configPath) nfsmount otherremote: \(drive.mountPath) --log-file someother.log --vfs-cache-mode writes"
        echo "not-a-pid garbage line"
        """])
        let service = RcloneService(
            configURL: URL(fileURLWithPath: configPath),
            binaries: binaries
        )
        let pids = await service.findRclonePids(drive: drive)
        #expect(pids == [4000001])
    }

    /// The former KNOWN LIMITATION, closed: two drives sharing one
    /// remote and subfolder each match only their own process, so an
    /// eject or reclaim can never kill the other drive's live rclone.
    @MainActor
    @Test func findRclonePidsNeverCrossMatchesTwoDrivesSharingARemote() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let driveA = CloudDrive(
            name: "Drive A", remoteName: "gdrive", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Drive A").path)
        let driveB = CloudDrive(
            name: "Drive B", remoteName: "gdrive", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Drive B").path)
        let configPath = fx.root.appendingPathComponent("rclone.conf").path
        let fakeRclonePath = fx.root.appendingPathComponent("fake-rclone").path
        let binaries = fx.fakeBinaries(["pgrep": """
        #!/bin/bash
        echo "4000001 \(fakeRclonePath) --config \(configPath) serve nfs gdrive: --log-file \(fx.root.path)/logs/\(driveA.id.uuidString).log"
        echo "4000002 \(fakeRclonePath) --config \(configPath) serve nfs gdrive: --log-file \(fx.root.path)/logs/\(driveB.id.uuidString).log"
        """])
        let service = RcloneService(
            configURL: URL(fileURLWithPath: configPath),
            binaries: binaries
        )
        let pidsA = await service.findRclonePids(drive: driveA)
        let pidsB = await service.findRclonePids(drive: driveB)
        #expect(pidsA == [4000001])
        #expect(pidsB == [4000002])
    }
}
