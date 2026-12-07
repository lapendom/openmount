import Testing
import Foundation
import Darwin

#if canImport(OpenMount)
@testable import OpenMount
#endif



/// MountManager behaviors whose production timing cannot be compressed:
/// the 30 second waitForMount deadline, the unmount exit ladder, the
/// adopted-pid SIGTERM/SIGKILL escalation, and the 20 second VFS stats
/// poll interval. Everything still runs against fake binaries with pids
/// at 4000000+ (or real, test-owned helper processes).
@Suite
struct MountManagerSlowTests {



    // MARK: - Fake scripts



    private func fakeRcloneScript(root: URL, mountMode: String, port: Int, mountPath: String) -> String {
        let flagName = "mounted-\(URL(fileURLWithPath: mountPath).lastPathComponent)"
        var lines = [
            "#!/bin/bash",
            #"ROOT="\#(root.path)""#,
            #"echo "$@" >> "$ROOT/rclone-calls.log""#,
            #"case "$*" in"#,
            #"  *" nfsmount "*|*" mount "*)"#,
            #"    log=""; prev="""#,
            #"    for a in "$@"; do"#,
            #"      if [ "$prev" = "--log-file" ]; then log="$a"; fi"#,
            #"      prev="$a""#,
            #"    done"#,
        ]
        switch mountMode {
        case "sticky":
            lines += [
                "    sleep 0.2",
                #"    { echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:\#(port)/"; } >> "$log""#,
                #"    touch "$ROOT/\#(flagName)""#,
                #"    trap 'exit 143' TERM"#,
                #"    while true; do sleep 0.1; done"#,
            ]
        default:
            lines += [
                #"    rm -f "$ROOT/unmounted-flag""#,
                "    sleep 0.2",
                #"    { echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:\#(port)/"; } >> "$log""#,
                #"    touch "$ROOT/\#(flagName)""#,
                #"    while [ ! -f "$ROOT/unmounted-flag" ]; do sleep 0.1; done"#,
                "    exit 0",
            ]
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
        let normalized = RcloneService.normalizeMountPath(mountPath)
        return """
        #!/bin/bash
        [ -f "\(root.path)/mounted-\(URL(fileURLWithPath: mountPath).lastPathComponent)" ] && echo "omsrc: on \(normalized) (nfsv4): "
        """
    }



    private func diskutilScript(root: URL, mountPath: String) -> String {
        """
        #!/bin/bash
        echo "diskutil $@" >> "\(root.path)/diskutil-calls.log"
        rm -f "\(root.path)"/mounted-*
        touch "\(root.path)/unmounted-flag"
        echo "Unmounted \(mountPath)"
        """
    }



    private func pgrepScript(lines: [String]) -> String {
        (["#!/bin/bash"] + lines.map { #"echo "\#($0)""# } + ["exit 0"]).joined(separator: "\n") + "\n"
    }

    private func writeFlag(_ fx: Fixtures, _ name: String) {
        try? "".write(to: fx.root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }



    @MainActor
    @discardableResult
    private func makeHarness(
        _ fx: Fixtures,
        mountMode: String = "cooperative",
        rcPort: Int = 4242,
        mountPath: String? = nil,
        extraScripts: [String: String] = [:],
        rcClientFactory: ((Int?, RCCredentials) -> RcloneRCClient?)? = nil
    ) -> (manager: MountManager, rclone: RcloneService, store: ConfigStore) {
        let path = mountPath ?? fx.root.appendingPathComponent("Vol").path
        var scripts = extraScripts
        scripts["rclone"] = fakeRcloneScript(root: fx.root, mountMode: mountMode, port: rcPort, mountPath: path)
        if scripts["diskutil"] == nil {
            scripts["diskutil"] = diskutilScript(root: fx.root, mountPath: path)
        }
        if scripts["mount"] == nil {
            scripts["mount"] = mountTableScript(root: fx.root, mountPath: path)
        }
        let binaries = fx.fakeBinaries(scripts)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        let deps = DependencyManager(directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let store = ConfigStore(directory: fx.root)
        let manager: MountManager
        if let rcClientFactory {
            manager = MountManager(
                store: store,
                rclone: rclone,
                dependencies: deps,
                rcClientFactory: rcClientFactory
            )
        } else {
            manager = MountManager(store: store, rclone: rclone, dependencies: deps)
        }
        return (manager, rclone, store)
    }



    private func makeDrive(_ fx: Fixtures, name: String = "Test Drive") -> CloudDrive {
        CloudDrive(
            name: name,
            remoteName: "omremote",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent(name).path
        )
    }



    @MainActor
    private func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return condition()
    }



    private func failedMessage(_ phase: MountPhase) -> String? {
        if case .failed(let message) = phase { return message }
        return nil
    }



    // MARK: - waitForMount deadline (30s, production constant)
    // The 30s timeout, the catch rollback's terminate, and the
    // stale-entry force unmount are covered by the merged
    // mountTimesOutAndForceUnmountsAStaleMountThatAppearedLate test in
    // MountManagerTests.

    // MARK: - Unmount exit ladder (rclone ignores the volume going away)



    @MainActor
    @Test func unmountTerminatesARcloneThatIgnoresTheUnmount() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountMode: "sticky", mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)



        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)



        // The fake rclone never sees the unmounted flag; LiveProcess
        // exitStatus(timeout: 10) escalates SIGTERM (the trap exits here).
        await manager.unmount(drive)



        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).pid == nil)
    }



    // MARK: - Mid-unmount phase (mutation-hole closure)

    /// The .unmounting phase is observable while the volume teardown
    /// is in flight (a mutation audit showed nothing asserted it; the
    /// gate caught the deletion only by line coverage).
    @MainActor
    @Test func unmountSpendsObservableTimeInTheUnmountingPhase() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Slow Unmount")
        let path = drive.mountPath
        // Slow diskutil: the unmount window stays open long enough
        // to sample the phase.
        let slowDiskutil = """
        #!/bin/bash
        echo "diskutil $@" >> "\"\(fx.root.path)\"/diskutil-calls.log"
        sleep 1
        rm -f "\"\(fx.root.path)\""/mounted-*
        touch "\"\(fx.root.path)\""/unmounted-flag
        echo "Unmounted \(path)"
        
        """
        let (manager, rclone, store) = makeHarness(
            fx, mountMode: "cooperative", mountPath: path,
            extraScripts: ["diskutil": slowDiskutil]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // Poll the phase while the unmount task runs: .unmounting
        // must be observed before the final .unmounted.
        let unmountTask = Task { await manager.unmount(drive) }
        var sawUnmounting = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if manager.phase(for: drive.id) == .unmounting { sawUnmounting = true }
            if manager.phase(for: drive.id) == .unmounted { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        await unmountTask.value
        #expect(sawUnmounting)
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    // MARK: - Adopted-pid escalation ladder (real test-owned processes)



    /// Reconciles a drive whose fake pgrep line carries the pid of a REAL
    /// helper process, then unmounts: waitForExternalExit must hold out
    /// for the 10s deadline and then SIGTERM the pid.
    @MainActor
    @Test func waitForExternalExitSendsSigtermAfterTheDeadline() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Adopted Term")
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Term",
                ]),
            ]
        )
        store.upsert(drive)
        // The mount table entry the fake pgrep process backs.
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == helper.pid)
        #expect(Shell.processAlive(pid: helper.pid))

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        let died = await waitFor(5) { !Shell.processAlive(pid: helper.pid) }
        #expect(died)
    }



    /// Same ladder, but the helper ignores SIGTERM: after the 3s grace the
    /// pid is re-checked and SIGKILL ends it.
    @MainActor
    @Test func waitForExternalExitEscalatesToSigkillWhenTermIsIgnored() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Adopted Kill")
        let helper = try LiveProcess(
            program: URL(fileURLWithPath: "/bin/bash"),
            arguments: ["-c", "trap '' TERM; sleep 30"]
        )
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Kill",
                ]),
            ]
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == helper.pid)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        let died = await waitFor(5) { !Shell.processAlive(pid: helper.pid) }
        #expect(died)
        // Defensive: never leave the helper behind.
        if Shell.processAlive(pid: helper.pid) {
            Shell.signal(pid: helper.pid, SIGKILL)
        }
    }



    // MARK: - VFS stats poller (20s interval, RC client seam)



    @MainActor
    @Test func unmountAsksRcloneToQuitGracefullyBeforeEscalating() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The RC client rides the stubbed transport; URLProtocolStub
        // records every request. Unmount must POST core/quit (the
        // graceful VFS flush) before the process exit ladder.
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        URLProtocolStub.clearRequests(prefix: "http://127.0.0.1:")
        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(URLProtocolStub.requestedURLs.contains { $0.hasSuffix("/core/quit") })
    }

    @MainActor
    @Test func statsPollerUpdatesCacheBytesThroughTheRCClient() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let stubPrefix = "http://127.0.0.1:47881"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":421},"inUse":1}"#),
            for: stubPrefix + "/vfs/stats"
        )
        defer { URLProtocolStub.removeResponse(for: stubPrefix + "/vfs/stats") }



        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx,
            rcPort: 47881,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)



        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).rcPort == 47881)



        // The poller sleeps 20s before its first tick.
        // The first tick is immediate (20s governs refreshes only).
        let updated = await waitFor(10) { manager.runtime(for: drive.id).cacheBytes == 421 }
        #expect(updated)



        await manager.unmount(drive)
    }
}
