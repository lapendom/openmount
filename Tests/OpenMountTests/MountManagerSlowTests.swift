// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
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
            #"  *" serve nfs "*|*" nfsmount "*|*" mount "*)"#,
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
                #"    { echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:\#(port)/"; echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:\#(port)/"; } >> "$log""#,
                #"    echo "$*" | grep -q " serve nfs " || touch "$ROOT/\#(flagName)""#,
                #"    trap 'exit 143' TERM"#,
                "    _om_wait=0",
                #"    while [ $_om_wait -lt 3000 ]; do sleep 0.1; _om_wait=$((_om_wait + 1)); done"#,
            ]
        default:
            lines += [
                #"    rm -f "$ROOT/unmounted-flag""#,
                "    sleep 0.2",
                #"    { echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:\#(port)/"; echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:\#(port)/"; } >> "$log""#,
                #"    echo "$*" | grep -q " serve nfs " || touch "$ROOT/\#(flagName)""#,
                "    _om_wait=0",
                #"    while [ $_om_wait -lt 3000 ]; do"#,
                #"      [ -f "$ROOT/unmounted-flag" ] && exit 0"#,
                #"      [ ! -d "$ROOT" ] && exit 0"#,
                "      sleep 0.1",
                #"      _om_wait=$((_om_wait + 1))"#,
                "    done",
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
        exit 0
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

    /// Fake ps reporting a fixed parent pid for any query.
    private func psScript(ppid: String) -> String {
        ([#"#!/bin/bash"#, #"echo "\#(ppid)""#, "exit 0"]).joined(separator: "\n") + "\n"
    }

    /// A helper script whose process ignores SIGTERM (exec inherits
    /// the ignored disposition): only escalation or a rescue can end
    /// it inside a test window.
    private func termProofHelperScript(_ fx: Fixtures) throws -> URL {
        let url = fx.root.appendingPathComponent("term-proof-helper.sh")
        try """
        #!/bin/bash
        trap '' TERM
        exec /bin/sleep 120
        """.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func writeFlag(_ fx: Fixtures, _ name: String) {
        try? "".write(to: fx.root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func removeFlag(_ fx: Fixtures, _ name: String) {
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent(name))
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
        if scripts["mount_nfs"] == nil {
            scripts["mount_nfs"] = [
                "#!/bin/bash",
                #"echo "$@" >> "\#(fx.root.path)/mount-nfs-calls.log""#,
                #"touch "\#(fx.root.path)/mounted-$(basename "${@: -1}")""#,
                "exit 0",
            ].joined(separator: "\n") + "\n"
        }
        if scripts["umount"] == nil {
            scripts["umount"] = [
                "#!/bin/bash",
                #"echo "umount $@" >> "\#(fx.root.path)/umount-calls.log""#,
                #"rm -f "\#(fx.root.path)"/mounted-*"#,
                #"touch "\#(fx.root.path)/unmounted-flag""#,
                "exit 0",
            ].joined(separator: "\n") + "\n"
        }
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

    /// The adoption kit: the RC port notice in the log, credentials in
    /// the store, and a reachable stubbed RC (the drain sees an empty
    /// upload queue). Reconciliation requires all three legs before it
    /// adopts; without them the mount is reclaimed by remounting.
    @MainActor
    private func prepareAdoptionKit(_ fx: Fixtures, drive: CloudDrive, port: Int) {
        let logs = fx.root.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try? "NOTICE : Serving remote control on http://127.0.0.1:\(port)/".write(
            to: logs.appendingPathComponent("\(drive.id.uuidString).log"),
            atomically: true, encoding: .utf8)
        RCCredentialStore.record(driveID: drive.id, user: "kit", password: "kit", in: fx.root)
        URLProtocolStub.setResponse(
            (200, statsBody(uploadsQueued: 0, uploadsInProgress: 0)),
            for: "http://127.0.0.1:\(port)/vfs/stats"
        )
    }

    // MARK: - Adopted-pid escalation ladder (real test-owned processes)




    /// Reconciles a drive whose fake pgrep line carries the pid of a REAL
    /// helper process, then unmounts: waitForExternalExit must hold out
    /// for the 10s deadline and then SIGTERM the pid.
    @MainActor
    @Test func waitForExternalExitSendsSigtermAfterTheDeadline() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47901
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
        let drive = makeDrive(fx, name: "Adopted Term")
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Term --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        store.upsert(drive)
        // The mount table entry the fake pgrep process backs.
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == helper.pid)
        #expect(Shell.processAlive(pid: helper.pid))

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        let died = await waitFor(30) { !Shell.processAlive(pid: helper.pid) }
        #expect(died)
    }



    /// Same ladder, but the helper ignores SIGTERM: after the 3s grace the
    /// pid is re-checked and SIGKILL ends it.
    @MainActor
    @Test func waitForExternalExitEscalatesToSigkillWhenTermIsIgnored() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47902
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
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
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Kill --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == helper.pid)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        let died = await waitFor(30) { !Shell.processAlive(pid: helper.pid) }
        #expect(died)
        // Defensive: never leave the helper behind.
        if Shell.processAlive(pid: helper.pid) {
            Shell.signal(pid: helper.pid, SIGKILL)
        }
    }

    /// The 13 Dec 2026 incident: a network blip broke both Google-Drive
    /// NFS mounts. The health check remounted them, but the adopted
    /// rclone processes backing them were never stopped: after the app
    /// restarts that had turned every owned session into an adopted
    /// one, each remount orphaned another rclone. Three stale serve
    /// processes were found on the live machine, sharing cache
    /// directories with the replacement sessions. The health-check
    /// remount must reap the adopted pid exactly like unmount does.
    @MainActor
    @Test func healthCheckRemountReapsTheAdoptedRclone() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47904
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
        let drive = makeDrive(fx, name: "Adopted Wake")
        // The stand-in for the adopted rclone: a real process that only
        // the reap can end inside the test window.
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Wake --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == helper.pid)
        #expect(manager.runtime(for: drive.id).isExternal)

        // The network blip: the mount table entry vanishes.
        removeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")
        manager.handleNetworkChange(online: true)

        // The drive must come back on a fresh session ...
        let remounted = await waitFor(30) {
            let pid = manager.runtime(for: drive.id).pid
            return pid != nil && pid != helper.pid && manager.phase(for: drive.id) == .mounted
        }
        #expect(remounted)
        // ... and the adopted rclone must be reaped, not orphaned.
        let reaped = await waitFor(20) { !Shell.processAlive(pid: helper.pid) }
        #expect(reaped)
        // Defensive: never leave the helper behind.
        if Shell.processAlive(pid: helper.pid) {
            Shell.signal(pid: helper.pid, SIGKILL)
        }
    }

    @MainActor
    @Test func startupSweepRetiresOrphanedRcloneFromEarlierSessions() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Sweep Me")
        // The stray: a real process only the sweep can end. Orphaned by
        // an earlier session (the v0.6.0-era leak class): its parent is
        // gone (the fake ps reports ppid 1, reparented to launchd), the
        // drive's mount is not live, but an rclone signed over to it is
        // still running. The fake pgrep reports it.
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47905 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        // No mounted-<name> flag: this drive has no live mount.

        await manager.sweepOrphanedHelpers()

        let reaped = await waitFor(25) { !Shell.processAlive(pid: helper.pid) }
        #expect(reaped)
    }

    @MainActor
    @Test func startupSweepLeavesLiveMountsAlone() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Still Live")
        // A live mount is reconcileAtLaunch's to adopt, never the
        // sweep's to kill: the server process behind a mounted volume
        // must survive the sweep untouched.
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47906 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")

        await manager.sweepOrphanedHelpers()

        #expect(Shell.processAlive(pid: helper.pid))
    }

    @MainActor
    @Test func startupSweepLeavesLiveMountsAtOnPathsAlone() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // A volume named "Skips on Ice" embeds " on " in the mount
        // table line itself. The table must still recognize the live
        // mount, or the sweep's rescue check goes blind and the server
        // behind the mounted volume dies - the invariant the test
        // above pins, driven through the adversarial path.
        let drive = makeDrive(fx, name: "Skips on Ice")
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47907 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        writeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")

        await manager.sweepOrphanedHelpers()

        #expect(Shell.processAlive(pid: helper.pid))
    }

    @MainActor
    @Test func startupSweepLeavesAnOwnedLiveSessionAlone() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Owned")
        // A drive this session mounted: an owned process handle and a
        // mounted phase. The mounted flag is then removed (the table no
        // longer vouches for the session) and the fake pgrep + ps
        // (ppid 1) are armed so ONLY the busy/owned guard stands between
        // the sweep and the owned server: deleting that guard must fail
        // this test, not be masked by a later rescue.
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": """
                #!/bin/bash
                pid=$(cat "\(fx.root.path)/owned-pid" 2>/dev/null)
                if [ -n "$pid" ]; then
                    echo "$pid \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:4242 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log"
                fi
                exit 0
                """,
                "ps": psScript(ppid: "1"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let ownedPid = manager.runtime(for: drive.id).pid
        #expect(ownedPid != nil)
        if let ownedPid {
            try? "\(ownedPid)".write(
                to: fx.root.appendingPathComponent("owned-pid"), atomically: true, encoding: .utf8)
        }
        removeFlag(fx, "mounted-\(URL(fileURLWithPath: drive.mountPath).lastPathComponent)")

        await manager.sweepOrphanedHelpers()

        #expect(manager.phase(for: drive.id) == .mounted)
        if let ownedPid {
            #expect(Shell.processAlive(pid: ownedPid))
        }
    }

    @MainActor
    @Test func startupSweepLeavesLiveParentedProcessesAlone() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Parented")
        // Same shape as the stray, but ps reports a live parent: an app
        // instance mid-mount or a terminal-run rclone. The ppid guard
        // must rescue it even though everything else matches.
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47907 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "999"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.sweepOrphanedHelpers()

        #expect(Shell.processAlive(pid: helper.pid))
    }

    @MainActor
    @Test func startupSweepRescuesAMountThatGoesLiveMidReap() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Mid Sweep")
        // The mount table reports the drive's entry only from its THIRD
        // read: the sweep's pre-check sees no mount, the pre-SIGTERM
        // verify still sees none (SIGTERM is sent and ignored), but the
        // post-grace verify sees the live mount - the process must be
        // rescued before the SIGKILL.
        let helper = try LiveProcess(program: termProofHelperScript(fx), arguments: [])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47908 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
                "mount": """
                #!/bin/bash
                n=$(cat "\(fx.root.path)/probe-count" 2>/dev/null || echo 0)
                n=$((n+1))
                echo $n > "\(fx.root.path)/probe-count"
                if [ "$n" -ge 3 ]; then
                    echo "omsrc: on \(drive.mountPath) (nfsv4): "
                fi
                exit 0
                """,
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.sweepOrphanedHelpers()

        #expect(Shell.processAlive(pid: helper.pid))
    }

    @MainActor
    @Test func startupSweepEscalatesToSigkillWhenTermIsIgnored() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Term Proof")
        // A true orphan that refuses SIGTERM: after the 3 s grace the
        // re-verified preconditions still hold, so the ladder
        // escalates to SIGKILL.
        let helper = try LiveProcess(program: termProofHelperScript(fx), arguments: [])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47909 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.sweepOrphanedHelpers()

        let reaped = await waitFor(25) { !Shell.processAlive(pid: helper.pid) }
        #expect(reaped)
    }

    @MainActor
    @Test func startupSweepFailsClosedWhenTheMountTableIsUnreadable() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Unreadable")
        // An unreadable mount table must abort the sweep before any
        // process is considered: "cannot verify" is never "nothing is
        // mounted".
        let helper = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"])
        defer {
            if Shell.processAlive(pid: helper.pid) {
                Shell.signal(pid: helper.pid, SIGKILL)
            }
        }
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "\(helper.pid) \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf serve nfs omremote: --addr 127.0.0.1:47910 --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
                "ps": psScript(ppid: "1"),
                "mount": """
                #!/bin/bash
                exit 1
                """,
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.sweepOrphanedHelpers()

        #expect(Shell.processAlive(pid: helper.pid))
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

        // Scoped clear: a broad "http://127.0.0.1:" wipe would erase the
        // request records of drain tests counting their own ports in
        // parallel (their statsRequestCount asserts would read low).
        URLProtocolStub.clearRequests(prefix: "http://127.0.0.1:4242")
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

    // MARK: - Safe unmount drain (waits for the VFS writeback queue)

    /// The drain input is the vfs/stats writeback counters; these tests
    /// flip the stubbed response mid-wait to simulate the queue draining,
    /// a server dying, or a deadline. Every test owns a unique stub port
    /// so parallel suites never read each other's canned responses. The
    /// unmounted-flag is the ordering witness: the fake diskutil touches
    /// it, so its absence proves the volume teardown has not started.
    private func statsBody(uploadsQueued: Int?, uploadsInProgress: Int?) -> String {
        let queued = uploadsQueued.map(String.init) ?? "null"
        let active = uploadsInProgress.map(String.init) ?? "null"
        return #"{"diskCache":{"bytesUsed":0,"uploadsInProgress":\#(active),"uploadsQueued":\#(queued)},"inUse":1}"#
    }

    private func statsRequestCount(_ prefix: String) -> Int {
        // Exact URL match, not prefix: the unmount flow also posts
        // core/quit (the graceful-exit flush) to the same RC port, and
        // the drain-counting assertions below mean "vfs/stats probes".
        URLProtocolStub.requestedURLs.filter { $0 == prefix + "/vfs/stats" }.count
    }

    private func flagExists(_ fx: Fixtures, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: fx.root.appendingPathComponent(name).path)
    }

    /// Mounts a drive whose RC client serves a stubbed vfs/stats. Mirrors
    /// statsPollerUpdatesCacheBytesThroughTheRCClient's wiring: the fake
    /// rclone announces the stub port, so the manager's rcClientFactory
    /// hands back the stubbed-session client.
    @MainActor
    private func mountDriveWithStubbedStats(
        _ fx: Fixtures, port: Int, body: String
    ) async -> (manager: MountManager, drive: CloudDrive) {
        let prefix = "http://127.0.0.1:\(port)"
        URLProtocolStub.setResponse((200, body), for: prefix + "/vfs/stats")
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx,
            rcPort: port,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        await manager.mount(drive)
        // Wait for the stats poller's immediate first tick to finish so it is
        // parked on its 20 s sleep and cannot race unmount's drain entry.
        _ = await waitFor(30) { manager.runtime(for: drive.id).cacheBytes != nil }
        return (manager, drive)
    }

    @MainActor
    @Test func unmountWithAnEmptyUploadQueueProceedsWithoutDraining() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47891"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47891, body: statsBody(uploadsQueued: 0, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        // Isolate the drain's requests from the poller's first tick.
        let ticked = await waitFor(30) { statsRequestCount(prefix) >= 1 }
        #expect(ticked)
        URLProtocolStub.clearRequests(prefix: prefix)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
        // The drain made at least the entry-probe stats call; an empty
        // queue never enters the poll loop (the poller's own 20 s tick
        // may add more on slow runners).
        #expect(statsRequestCount(prefix) >= 1)
    }

    @MainActor
    @Test func unmountWaitsForPendingUploadsBeforeTearingDownTheVolume() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47892"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47892, body: statsBody(uploadsQueued: 3, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        let unmountTask = Task { await manager.unmount(drive) }
        let observed = await waitFor(30) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == 3
        }
        #expect(observed)
        // While the drain waits, the volume teardown has not started: the
        // phase is mid-unmount and the fake diskutil never ran.
        #expect(manager.phase(for: drive.id) == .unmounting)
        #expect(!flagExists(fx, "unmounted-flag"))

        // The queue drains on the next poll: the unmount completes.
        URLProtocolStub.setResponse(
            (200, statsBody(uploadsQueued: 0, uploadsInProgress: 0)),
            for: prefix + "/vfs/stats"
        )
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
        #expect(flagExists(fx, "unmounted-flag"))
        #expect(statsRequestCount(prefix) >= 2)
    }

    @MainActor
    @Test func unmountGivesUpWaitingAtTheDrainDeadlineAndProceeds() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47893"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47893, body: statsBody(uploadsQueued: 7, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 2) }
        let observed = await waitFor(30) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == 7
        }
        #expect(observed)
        #expect(manager.phase(for: drive.id) == .unmounting)
        #expect(!flagExists(fx, "unmounted-flag"))

        // The queue never drains; the 2s deadline lets the unmount proceed.
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
        #expect(flagExists(fx, "unmounted-flag"))
    }

    @MainActor
    @Test func skipUploadDrainEndsTheWaitAndProceeds() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47894"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47894, body: statsBody(uploadsQueued: 5, uploadsInProgress: 2)
        )
        #expect(manager.phase(for: drive.id) == .mounted)
        manager.drainPollIntervalNanoseconds = 50_000_000

        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 30) }
        let observed = await waitFor(30) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == 7
        }
        #expect(observed)

        manager.skipUploadDrain(for: drive.id)
        let unmounted = await waitFor(10) { manager.phase(for: drive.id) == .unmounted }
        #expect(unmounted)
        await unmountTask.value
        // The skip flag never outlives its drain, and the runtime is clean.
        #expect(manager.uploadDrainSkips.isEmpty)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    @MainActor
    @Test func unmountProceedsWithoutWaitingWhenUploadStatsAreUnavailable() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47895"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47895, body: statsBody(uploadsQueued: 0, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        // The RC server dies between the poller's first tick (which saw the
        // good body) and the unmount: the drain's entry probe now hits the
        // 500, cannot observe the queue, and must fail open immediately -
        // the same R3 path the legacy unmount tests take via a refused
        // loopback connection. The stub must be flipped AFTER the helper
        // mounts (the helper registers the good body for this same key,
        // and setResponse is last-write-wins).
        URLProtocolStub.setResponse((500, "boom"), for: prefix + "/vfs/stats")
        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    @MainActor
    @Test func unmountProceedsWhenUploadStatsBecomeUnavailableMidDrain() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47896"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47896, body: statsBody(uploadsQueued: 4, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)
        manager.drainPollIntervalNanoseconds = 50_000_000

        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 30) }
        let observed = await waitFor(30) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == 4
        }
        #expect(observed)

        // The RC server dies mid-drain: stop waiting (usually rclone is
        // gone), proceed with the last known count.
        URLProtocolStub.setResponse((500, "boom"), for: prefix + "/vfs/stats")
        let unmounted = await waitFor(10) { manager.phase(for: drive.id) == .unmounted }
        #expect(unmounted)
        await unmountTask.value
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    @MainActor
    @Test func aStaleSkipRequestDoesNotShortCircuitTheNextDrain() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47897"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47897, body: statsBody(uploadsQueued: 5, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        // A skip requested before any unmount is stale: the next drain
        // must clear it and still wait.
        manager.skipUploadDrain(for: drive.id)
        #expect(manager.uploadDrainSkips.contains(drive.id))

        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 2) }
        let observed = await waitFor(30) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == 5
        }
        #expect(observed)
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.uploadDrainSkips.isEmpty)
    }

    @MainActor
    @Test func forceUnmountSkipsTheUploadDrain() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47898"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47898, body: statsBody(uploadsQueued: 9, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        // Isolate the drain's requests from the poller's first tick.
        let ticked = await waitFor(30) { statsRequestCount(prefix) >= 1 }
        #expect(ticked)
        URLProtocolStub.clearRequests(prefix: prefix)

        // Explicit force skips the drain entirely.
        await manager.unmount(drive, force: true)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(statsRequestCount(prefix) == 0)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    @MainActor
    @Test func ejectAllHonorsTheDrainDeadline() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:47899"
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/stats") }
        let (manager, drive) = await mountDriveWithStubbedStats(
            fx, port: 47899, body: statsBody(uploadsQueued: 3, uploadsInProgress: 0)
        )
        #expect(manager.phase(for: drive.id) == .mounted)

        // A short deadline (the quit path's budget): the queue never
        // drains, so ejectAll must still finish within the window.
        let ejectTask = Task { await manager.ejectAll(drainDeadline: 1) }
        let unmounted = await waitFor(30) { manager.phase(for: drive.id) == .unmounted }
        #expect(unmounted)
        await ejectTask.value
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    // MARK: - Pending upload counts while mounted (issue #10 item 2a)

    @MainActor
    @Test func statsPollerSurfacesPendingUploadsOnMountedRows() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let stubPrefix = "http://127.0.0.1:47871"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":421,"uploadsInProgress":1,"uploadsQueued":2},"inUse":1}"#),
            for: stubPrefix + "/vfs/stats"
        )
        defer { URLProtocolStub.removeResponse(for: stubPrefix + "/vfs/stats") }

        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx,
            rcPort: 47871,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // The first tick is immediate: the pending count is visible on
        // the mounted row right away (queued + in-flight summed).
        // 30 s: 2-core CI runners can starve the poller's first tick
        // past 10 s (the fd86110/bab8384 CI-starvation class).
        let surfaced = await waitFor(30) { manager.runtime(for: drive.id).uploadsPending == 3 }
        #expect(surfaced)
        // Diagnostics for the surfaced failure: which observation landed?
        let rt = manager.runtime(for: drive.id)
        #expect(rt.rcPort == 47871)
        #expect(rt.cacheBytes == 421)
        #expect(rt.uploadsPending == 3)

        await manager.unmount(drive, force: true)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }

    @MainActor
    @Test func unmountClearsTheMountedPhaseUploadCountBeforeTearingDown() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let stubPrefix = "http://127.0.0.1:47872"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":99,"uploadsInProgress":5},"inUse":1}"#),
            for: stubPrefix + "/vfs/stats"
        )
        let drive = makeDrive(fx, name: "Stale Count")
        // Sticky fake rclone: it ignores the unmount flag, so the exit
        // ladder holds the .unmounting window open (10 s) deterministically.
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: "sticky",
            rcPort: 47872,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let surfaced = await waitFor(30) { manager.runtime(for: drive.id).uploadsPending == 5 }
        #expect(surfaced)
        // Diagnostics: which observation landed?
        let rt = manager.runtime(for: drive.id)
        #expect(rt.rcPort == 47872)
        #expect(rt.cacheBytes == 99)
        #expect(rt.uploadsPending == 5)

        // The stats stub dies: the drain's entry probe must fail open,
        // and the stale mounted-phase count must not read as a drain in
        // progress (no "Waiting for N uploads..." lie, no stop item).
        URLProtocolStub.removeResponse(for: stubPrefix + "/vfs/stats")
        let unmountTask = Task { await manager.unmount(drive) }
        let cleared = await waitFor(10) {
            manager.phase(for: drive.id) == .unmounting
                && manager.runtime(for: drive.id).uploadsPending == nil
        }
        #expect(cleared)
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)
    }
}
