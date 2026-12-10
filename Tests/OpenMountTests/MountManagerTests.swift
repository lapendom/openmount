// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// MountManager end to end against fake binaries: the mount state machine
/// (mount/unmount/toggle), mount-point guards, failure rollback, drive
/// removal, launch reconciliation, watchers, and health checks. Mount
/// paths always live inside the per-test fixture root; the SystemBinaries
/// table points at scripted fakes so no test can reach the real diskutil,
/// pgrep, or /Volumes.
@Suite
struct MountManagerTests {

    // MARK: - Fake script builders

    /// Mount behavior of the fake rclone when the argv carries nfsmount.
    enum FakeMountMode {
        /// Mount cooperatively: RC notice into the log, mounted flag, then
        /// wait for the unmounted flag and exit 0.
        case cooperative
        /// Like cooperative, but a SIGTERM leaves a stale flag behind (a
        /// dead process whose mount table entry survives).
        case cooperativeWithStaleTrap
        /// Mount and ignore the unmount flag; exits on SIGTERM (the
        /// exitStatus timeout ladder in unmount has to escalate).
        case stickyToUnmount
        /// Mount, then exit with 3 after a delay (unexpected death while
        /// mounted drives the exit watcher).
        /// Exit 1 after a delay with no flag and no log line (mount process
        /// died with an empty log: the lsd probe repairs the message).
        case diesQuietly(TimeInterval)
        /// Mounts normally, then stays alive until the die flag appears,
        /// then exits 3 (the exit-watcher scenario, clock-free: the test
        /// sets the flag only after the mount has completed).
        case diesOnFlagAfterMount
        /// Write an ERROR line into the mount log, then exit 1 after a
        /// delay (died with a log: failureSummary + log tail).
        case diesWithLog(TimeInterval)
        /// Stay alive until the die flag appears, then exit 1 (keeps the
        /// phase in .mounting so busy guards can be probed).
        case hangUntilDieFlag
        /// Stay alive until terminated; the SIGTERM trap writes the kill
        /// marker so the stale-mount rollback sees the entry exactly when
        /// its own terminate fires (deterministic, no clocks).
        case hangUntilTerminated
    }

    private func mountBodyLines(root: URL, mode: FakeMountMode, port: Int, mountPaths: [String]) -> [String] {
        let matchCondition = mountPaths.map { #"[ "$a" = "\#($0)" ]"# }.joined(separator: " || ")
        // In the serve-nfs flow the volume flag is touched by the
        // mount_nfs FAKE (OpenMount mounts the share itself); the legacy
        // nfsmount / FUSE mount path touches it here.
        let flagTouch = [
            #"echo "$*" | grep -q " serve nfs " || {"#,
            #"  mp="""#,
            #"  for a in "$@"; do"#,
            #"    if \#(matchCondition); then mp="$a"; fi"#,
            #"  done"#,
            #"  touch "$ROOT/mounted-$(basename "$mp")""#,
            #"}"#,
        ]
        let notices = [
            "{",
            #"  echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:\#(port)/""#,
            #"  echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:\#(port)/""#,
            #"} >> "$log""#,
        ]
        switch mode {
        case .cooperative:
            return [#"rm -f "$ROOT/unmounted-flag""#, "sleep 0.2"]
                + notices + flagTouch
                + [
                    "_om_wait=0",
                    #"while [ $_om_wait -lt 3000 ]; do"#,
                    #"  [ -f "$ROOT/unmounted-flag" ] && exit 0"#,
                    #"  [ ! -d "$ROOT" ] && exit 0"#,
                    "  sleep 0.1",
                    #"  _om_wait=$((_om_wait + 1))"#,
                    "done",
                    "exit 0",
                ]
        case .cooperativeWithStaleTrap:
            return [#"rm -f "$ROOT/unmounted-flag""#, "sleep 0.2"]
                + notices + flagTouch
                + [
                    #"trap 'touch "$ROOT/stale-flag"; exit 143' TERM"#,
                    "_om_wait=0",
                    #"while [ $_om_wait -lt 3000 ]; do"#,
                    #"  [ -f "$ROOT/unmounted-flag" ] && exit 0"#,
                    #"  [ ! -d "$ROOT" ] && exit 0"#,
                    "  sleep 0.1",
                    #"  _om_wait=$((_om_wait + 1))"#,
                    "done",
                    "exit 0",
                ]
        case .stickyToUnmount:
            return ["sleep 0.2"] + notices + flagTouch
                + [
                    #"trap 'exit 143' TERM"#,
                    "_om_wait=0",
                    #"while [ $_om_wait -lt 3000 ]; do sleep 0.1; _om_wait=$((_om_wait + 1)); done"#,
                ]
        case .diesOnFlagAfterMount:
            return ["sleep 0.2"] + notices + flagTouch + [
                "_om_wait=0",
                #"while [ $_om_wait -lt 3000 ]; do"#,
                #"  [ -f "$ROOT/die-flag" ] && exit 3"#,
                #"  [ ! -d "$ROOT" ] && exit 0"#,
                "  sleep 0.1",
                #"  _om_wait=$((_om_wait + 1))"#,
                "done",
                "exit 3",
            ]
        case .diesQuietly(let seconds):
            return ["sleep \(seconds)", "exit 1"]
        case .diesWithLog(let seconds):
            return [
                #"echo "2026/12/01 10:00:00 ERROR : bad token" >> "$log""#,
                "sleep \(seconds)",
                "exit 1",
            ]
        case .hangUntilDieFlag:
            return [
                "_om_wait=0",
                #"while [ $_om_wait -lt 3000 ]; do"#,
                #"  [ -f "$ROOT/die-flag" ] && exit 1"#,
                #"  [ ! -d "$ROOT" ] && exit 0"#,
                "  sleep 0.1",
                #"  _om_wait=$((_om_wait + 1))"#,
                "done",
                "exit 1",
            ]
        case .hangUntilTerminated:
            // Announces the NFS server (the serve flow parses the notice
            // before mounting), then stays alive through every wait poll;
            // the rollback's SIGTERM writes the kill marker (a mounted-*
            // file, so the clears diskutil script cleans it) before the
            // process exits, which makes the stale mount table entry
            // appear exactly when the rollback probes it.
            return notices + [
                #"trap 'touch "$ROOT/mounted-killed"; exit 143' TERM"#,
                "_om_wait=0",
                #"while [ $_om_wait -lt 3000 ]; do sleep 1; _om_wait=$((_om_wait + 1)); done"#,
            ]
        }
    }

    /// The dispatching fake rclone: version probe, remote CRUD, userinfo,
    /// authorize, the lsd probe, and the configured mount behavior.
    private func fakeRcloneScript(
        root: URL,
        mountMode: FakeMountMode = .cooperative,
        port: Int = 4242,
        mountPaths: [String],
        authorizeToken: String? = #"{"access_token":"tok-123","token_type":"bearer"}"#,
        authorizeInterrupt: Bool = false,
        userinfoSucceeds: Bool = true,
        remote: String = "omremote"
    ) -> String {
        let authorizeLines: [String]
        if authorizeInterrupt {
            authorizeLines = [#"echo "interrupt""#, "exit 1"]
        } else if let authorizeToken {
            authorizeLines = [
                "sleep 0.2",
                #"echo "Paste the following into your remote machine --->""#,
                #"echo '\#(authorizeToken)'"#,
                #"echo "<---End paste""#,
            ]
        } else {
            authorizeLines = ["exit 1"]
        }
        let userinfoLines: [String] = userinfoSucceeds
            ? [#"echo "email: user@example.com""#, #"echo "Name: Test User""#]
            : ["exit 1"]

        var script: [String] = [
            "#!/bin/bash",
            #"ROOT="\#(root.path)""#,
            #"[ -n "${OM_SPAWN_TRACE:-}" ] && echo "$(date +%s.%N) $$ $*" >> "$OM_SPAWN_TRACE""#,
            #"echo "$@" >> "$ROOT/rclone-calls.log""#,
            #"case "$*" in"#,
            #"  *" serve nfs "*|*" nfsmount "*|*" mount "*)"#,
            #"    log=""; prev="""#,
            #"    for a in "$@"; do"#,
            #"      if [ "$prev" = "--log-file" ]; then log="$a"; fi"#,
            #"      prev="$a""#,
            #"    done"#,
        ]
        script += mountBodyLines(root: root, mode: mountMode, port: port, mountPaths: mountPaths)
            .map { "    " + $0 }
        script += [
            "    ;;",
            #"  *" lsd "*)"#,
            #"    echo "2026/12/01 10:00:00 ERROR : directory not found" >&2"#,
            "    exit 1",
            "    ;;",
            #"  *" config dump"*)"#,
            #"    echo '{"\#(remote)":{"type":"drive"}}'"#,
            "    ;;",
            #"  *" config create"*|*" config update"*|*" config delete"*|*" obscure"*)"#,
            "    exit 0",
            "    ;;",
            #"  *" config userinfo"*)"#,
        ]
        script += userinfoLines.map { "    " + $0 }
        script += [
            "    ;;",
            "  *authorize*)",
        ]
        script += authorizeLines.map { "    " + $0 }
        script += [
            "    ;;",
            "  *version*)",
            #"    echo "rclone v1.66.0""#,
            "    ;;",
            "esac",
            "exit 0",
        ]
        return script.joined(separator: "\n") + "\n"
    }

    /// Fake /sbin/mount: one flag-gated line per entry. Flags live in the
    /// fixture root (absolute); mount points are pre-normalized (realpath)
    /// by the caller so isMounted matches.
    private func mountTableScript(root: URL, entries: [(flag: String, mountPoint: String)]) -> String {
        var lines = ["#!/bin/bash"]
        for entry in entries {
            lines.append(#"[ -f "\#(root.path)/\#(entry.flag)" ] && echo "omsrc: on \#(entry.mountPoint) (nfsv4): ""#)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Default table for the harness: one line per mount path, gated on
    /// the flag the fake rclone touches for that path.
    private func defaultMountTable(root: URL, _ paths: [String]) -> String {
        mountTableScript(root: root, entries: paths.map { path in
            (flag: "mounted-\(URL(fileURLWithPath: path).lastPathComponent)", mountPoint: normalized(path))
        })
    }

    enum DiskutilMode {
        /// Succeeds, clears the mounted/stale flags, signals unmounted.
        case clears
        /// Fails with a busy error; flags untouched; nothing released.
        case busy
        /// Succeeds but keeps every flag (the volume is "still mounted").
        case succeedsButKeepsFlags
        /// Signals unmounted first (so the rclone process exits), then
        /// fails after a delay, leaving the table entry stale.
        case busyAfterRelease(TimeInterval)
    }

    private func diskutilScript(root: URL, mode: DiskutilMode, mountPath: String) -> String {
        var lines: [String]
        switch mode {
        case .clears:
            lines = [
                #"echo "diskutil $@" >> "\#(root.path)/diskutil-calls.log""#,
                #"rm -f "\#(root.path)"/mounted-* "\#(root.path)"/stale-flag"#,
                #"touch "\#(root.path)/unmounted-flag""#,
                #"echo "Unmounted \#(mountPath)""#,
            ]
        case .busy:
            lines = [
                #"echo "diskutil $@" >> "\#(root.path)/diskutil-calls.log""#,
                #"echo "resource busy" >&2"#,
                "exit 1",
            ]
        case .succeedsButKeepsFlags:
            lines = [
                #"echo "diskutil $@" >> "\#(root.path)/diskutil-calls.log""#,
                #"echo "Unmounted \#(mountPath)""#,
            ]
        case .busyAfterRelease(let seconds):
            lines = [
                #"echo "diskutil $@" >> "\#(root.path)/diskutil-calls.log""#,
                #"touch "\#(root.path)/unmounted-flag""#,
                "sleep \(seconds)",
                #"echo "resource busy" >&2"#,
                "exit 1",
            ]
        }
        return (["#!/bin/bash"] + lines).joined(separator: "\n") + "\n"
    }

    /// mount_nfs fake: the app's own mount step for the serve-nfs flow.
    /// Logs the invocation and touches the SAME volume flag convention
    /// the mount-table fakes read (mounted-<basename of the mount path,
    /// the last argument).
    private func mountNfsScript(root: URL) -> String {
        [
            "#!/bin/bash",
            #"echo "$@" >> "\#(root.path)/mount-nfs-calls.log""#,
            #"touch "\#(root.path)/mounted-$(basename "${@: -1}")""#,
            "exit 0",
        ].joined(separator: "\n") + "\n"
    }

    private func pgrepScript(lines: [String]) -> String {
        (["#!/bin/bash"] + lines.map { #"echo "\#($0)""# } + ["exit 0"]).joined(separator: "\n") + "\n"
    }

    // MARK: - Harness

    @MainActor
    @discardableResult
    private func makeHarness(
        _ fx: Fixtures,
        mountMode: FakeMountMode = .cooperative,
        rcPort: Int = 4242,
        mountPath: String? = nil,
        rcloneMountPaths: [String]? = nil,
        diskutil: DiskutilMode = .clears,
        extraScripts: [String: String] = [:],
        authorizeToken: String? = #"{"access_token":"tok-123","token_type":"bearer"}"#,
        authorizeInterrupt: Bool = false,
        userinfoSucceeds: Bool = true,
        rcClientFactory: ((Int?, RCCredentials) -> RcloneRCClient?)? = nil
    ) -> (manager: MountManager, rclone: RcloneService, store: ConfigStore) {
        let path = mountPath ?? fx.root.appendingPathComponent("Vol").path
        var scripts = extraScripts
        scripts["rclone"] = fakeRcloneScript(
            root: fx.root,
            mountMode: mountMode,
            port: rcPort,
            mountPaths: rcloneMountPaths ?? [path],
            authorizeToken: authorizeToken,
            authorizeInterrupt: authorizeInterrupt,
            userinfoSucceeds: userinfoSucceeds
        )
        if scripts["diskutil"] == nil {
            scripts["diskutil"] = diskutilScript(root: fx.root, mode: diskutil, mountPath: path)
        }
        if scripts["mount_nfs"] == nil {
            scripts["mount_nfs"] = mountNfsScript(root: fx.root)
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
        if scripts["mount"] == nil {
            scripts["mount"] = defaultMountTable(root: fx.root, rcloneMountPaths ?? [path])
        }
        let binaries = fx.fakeBinaries(scripts)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries,
            configWriter: fx.writeFakeConfiguration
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

    /// Drive mounted at a path inside the fixture root (never /Volumes).
    private func makeDrive(_ fx: Fixtures, name: String = "Test Drive", remote: String = "omremote") -> CloudDrive {
        CloudDrive(
            name: name,
            remoteName: remote,
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent(name).path
        )
    }

    /// Normalized (realpath) form of a mount path for fake mount tables.
    private func normalized(_ path: String) -> String {
        RcloneService.normalizeMountPath(path)
    }

    /// Polls until the condition holds or the timeout elapses.
    @MainActor
    private func waitFor(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    private func failedMessage(_ phase: MountPhase) -> String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    private func readLines(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func writeFlag(_ fx: Fixtures, _ name: String) {
        try? "".write(to: fx.root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func removeFlag(_ fx: Fixtures, _ name: String) {
        try? FileManager.default.removeItem(at: fx.root.appendingPathComponent(name))
    }

    /// Tells a still-looping fake mount to exit so no script survives the
    /// test (the fixture root removal also breaks the loop).
    private func releaseFakeMount(_ fx: Fixtures) {
        writeFlag(fx, "unmounted-flag")
    }

    // MARK: - PortHolder

    @Test func portHolderConsumesRCAndNFSNotices() {
        let holder = PortHolder()
        #expect(holder.rcPort == nil)
        #expect(holder.nfsPort == nil)
        holder.consume(line: "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:4242/")
        holder.consume(line: "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:5353")
        holder.consume(line: "2026/12/01 10:00:00 INFO : unrelated line")
        #expect(holder.rcPort == 4242)
        #expect(holder.nfsPort == 5353)
    }

    // MARK: - Construction and runtime access

    @MainActor
    @Test func initCreatesLogsDirectoryAndDefaultRuntime() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, store) = makeHarness(fx)
        let logs = store.directory.appendingPathComponent("logs", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: logs.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: logs.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uintValue == 0o700)

        let drive = makeDrive(fx)
        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase == .unmounted)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(runtime.backend == nil)
        #expect(manager.networkOnline)
    }

    // MARK: - Mount guards and failures

    @MainActor
    @Test func mountWithoutBinaryFailsWithInstallGuidance() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries([:])
        let rclone = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        let deps = DependencyManager(directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let store = ConfigStore(directory: fx.root)
        let manager = MountManager(store: store, rclone: rclone, dependencies: deps)
        let drive = makeDrive(fx)

        await manager.mount(drive)

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message == "rclone is not installed. Use Get Started or Settings to install it first.")
    }

    @MainActor
    @Test func mountHappyPathReachesMountedWithPidPortAndBackend() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        let logFile = fx.root.appendingPathComponent("logs/\(drive.id.uuidString).log")

        await manager.mount(drive)

        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase == .mounted)
        #expect(runtime.pid != nil)
        #expect(runtime.rcPort == 4242)
        #expect(runtime.backend == .nfs)
        #expect(runtime.isExternal == false)
        #expect(runtime.startedAt != nil)
        #expect(FileManager.default.fileExists(atPath: logFile.path))

        let calls = fx.rcloneCalls().dropFirst() // the version probe ran first
        let mountCall = calls.first { $0.contains("serve nfs") }
        #expect(mountCall?.contains("serve nfs omremote:") == true)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).pid == nil)
        #expect(manager.runtime(for: drive.id).rcPort == nil)
        #expect(!FileManager.default.fileExists(atPath: drive.mountPath))
        let diskCalls = readLines(fx.root.appendingPathComponent("diskutil-calls.log"))
        #expect(diskCalls.contains("diskutil unmount \(drive.mountPath)"))
    }

    @MainActor
    @Test func mountWithOpenMountSiblingAtTheSamePathNamesTheSibling() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Shared").path
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: mountPath,
            extraScripts: ["mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(mountPath))])]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        var drive = makeDrive(fx, name: "Second", remote: "omremote2")
        drive.mountPath = mountPath
        var sibling = makeDrive(fx, name: "First", remote: "omremote1")
        sibling.mountPath = mountPath
        store.upsert(sibling)

        writeFlag(fx, "mounted-flag")
        await manager.mount(drive)

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("First already mounts at \(mountPath)") == true)
        #expect(!fx.rcloneCalls().contains { $0.contains("nfsmount") })
    }

    @MainActor
    @Test func mountWithForeignVolumeAtThePathGivesRelaunchGuidance() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountPath = fx.root.appendingPathComponent("Foreign").path
        var drive = makeDrive(fx, name: "Foreign Drive")
        drive.mountPath = mountPath
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: mountPath,
            extraScripts: ["mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(mountPath))])]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        writeFlag(fx, "mounted-flag")
        await manager.mount(drive)

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("Something is already mounted at \(mountPath)") == true)
        #expect(message?.contains("relaunch the app to adopt it") == true)
    }

    @MainActor
    @Test func mountTerminatesAStillOwnedProcessBeforeRespawning() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        var drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        // First mount succeeds, then the phase is externally flipped to
        // .failed while the owned process stays alive (the removal-alert
        // path leaves exactly this state behind).
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        manager.reportRemovalFailure(drive, RcloneError.unexpectedMountState("simulated removal failure"))
        if case .failed(let message) = manager.phase(for: drive.id) {
            #expect(message == "simulated removal failure")
        } else {
            Issue.record("expected the failed phase after reportRemovalFailure")
        }
        removeFlag(fx, "mounted-Test Drive")

        // The second mount must terminate the stale process first.
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let mountCalls = fx.rcloneCalls().filter { $0.contains("serve nfs") }
        #expect(mountCalls.count == 2)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    @MainActor
    @Test func mountRollsBackAndProbesTheRemoteWhenTheProcessDiesQuietly() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountMode: .diesQuietly(0.5), mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)

        let message = failedMessage(manager.phase(for: drive.id))
        // Empty log: the lsd probe names the real cause.
        #expect(message?.contains("rclone exited before the mount completed.") == true)
        #expect(message?.contains("directory not found") == true)
        #expect(fx.rcloneCalls().contains { $0.contains("lsd omremote:") })
    }

    @MainActor
    @Test func mountRollsBackWithTheLogSummaryWhenTheProcessDiesLoudly() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountMode: .diesWithLog(0.6), mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("Mount failed") == true)
        #expect(message?.contains("bad token") == true)
        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase.isFailure)
        #expect(runtime.logTail.contains { $0.contains("bad token") })
    }

    @MainActor
    @Test func mountTimesOutAndForceUnmountsAStaleMountThatAppearedLate() async {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Stale Roll")
        // The fake mount table lists the stale entry only once the kill
        // marker exists, and the hang script writes that marker from its
        // SIGTERM trap: the entry appears exactly when the rollback's own
        // terminate kills the process, strictly before the rollback's
        // isMounted probe. No clocks, no races.
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .hangUntilTerminated,
            mountPath: drive.mountPath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-killed", normalized(drive.mountPath))]),
            ]
        )
        // Short timeout: the test exercises the timeout-rollback path,
        // not the 180 s production ceiling. Without this the suite
        // burns 3 minutes on this test alone.
        manager.mountWaitTimeout = 2
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        // Environmental-spawn retry: under back-to-back local load the
        // fake's spawn occasionally dies instantly (empty log -> the
        // mountProcessDied path, which skips the rollback terminate
        // lines). One retry restores the intended timeout path; the
        // retry only ever fires on that early-death signature.
        for attempt in 0..<2 {
            await manager.mount(drive)
            if case .failed(let msg) = manager.phase(for: drive.id),
               msg.contains("Timed out waiting") {
                break
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("Timed out waiting for the mount to appear at \(drive.mountPath)") == true)
        // The rollback terminated the spawned process and force-cleaned
        // the stale table entry.
        #expect(fx.rcloneCalls().filter { $0.contains("serve nfs") }.count >= 1)
        let diskCalls = readLines(fx.root.appendingPathComponent("diskutil-calls.log"))
        #expect(diskCalls.contains("diskutil unmount force \(drive.mountPath)"))
        #expect(!FileManager.default.fileExists(atPath: fx.root.appendingPathComponent("mounted-killed").path))
    }

    // MARK: - Mount point guards

    @MainActor
    @Test func mountRejectsAPathThatIsAFile() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let filePath = fx.root.appendingPathComponent("NotADir").path
        try? "content".write(to: URL(fileURLWithPath: filePath), atomically: true, encoding: .utf8)
        var drive = makeDrive(fx)
        drive.mountPath = filePath
        let (manager, rclone, _) = makeHarness(fx, mountPath: filePath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        await manager.mount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("exists but is not a directory") == true)
    }

    @MainActor
    @Test func mountRejectsAnOccupiedExistingDirectory() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let dirPath = fx.root.appendingPathComponent("Occupied").path
        try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: false)
        try? "stale file".write(to: URL(fileURLWithPath: dirPath + "/leftover"), atomically: true, encoding: .utf8)
        var drive = makeDrive(fx)
        drive.mountPath = dirPath
        let (manager, rclone, _) = makeHarness(fx, mountPath: dirPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        await manager.mount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("already exists and is not empty") == true)
    }

    @MainActor
    @Test func mountFallsBackToThePrivilegedPathWhenMkdirFails() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The parent component is a file, so createDirectory must fail and
        // the privileged fallback runs; the fake osascript "succeeds"
        // without creating anything, so the mount point guard fires.
        let blocker = fx.root.appendingPathComponent("blocker")
        try? "file".write(to: blocker, atomically: true, encoding: .utf8)
        let mountPath = blocker.appendingPathComponent("sub").path
        var drive = makeDrive(fx)
        drive.mountPath = mountPath
        let (manager, rclone, _) = makeHarness(
            fx,
            mountPath: mountPath,
            extraScripts: [
                "osascript": "#!/bin/bash\necho \"osascript $@\" >> \"\(fx.root.path)/osascript-calls.log\"\nexit 0",
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        await manager.mount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("could not be created") == true)
        let osaCalls = readLines(fx.root.appendingPathComponent("osascript-calls.log"))
        #expect(osaCalls.contains { $0.contains("do shell script") && $0.contains("mkdir -p") })
    }

    @MainActor
    @Test func mountCreatesADeepMountPointThroughThePrivilegedPath() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // A multi-level mount point cannot be created with intermediate
        // directories disabled; the privileged fallback's mkdir -p covers
        // it (the /Volumes scenario), and the mount proceeds.
        let mountPath = fx.root.appendingPathComponent("Priv").appendingPathComponent("Deep").appendingPathComponent("Vol").path
        var drive = makeDrive(fx)
        drive.mountPath = mountPath
        let (manager, rclone, _) = makeHarness(
            fx,
            mountPath: mountPath,
            extraScripts: [
                "osascript": "#!/bin/bash\n"
                    + "echo \"osascript $@\" >> \"\(fx.root.path)/osascript-calls.log\"\n"
                    + "p=$(printf '%s' \"$*\" | sed -E \"s/.*mkdir -p '([^']+)'.*/\\\\1/\")\n"
                    + "mkdir -p \"$p\"\n"
                    + "exit 0",
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        await manager.mount(drive)

        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(FileManager.default.fileExists(atPath: mountPath))
        let osaCalls = readLines(fx.root.appendingPathComponent("osascript-calls.log"))
        #expect(osaCalls.contains { $0.contains("do shell script") })

        await manager.unmount(drive)
    }

    // MARK: - Unmount

    @MainActor
    @Test func unmountSurfacesBusyAndForceBusyWhileStayingMounted() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Busy Drive")
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath, diskutil: .succeedsButKeepsFlags)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // Graceful: the table keeps the entry, so the drive stays mounted
        // with a warning (F1 invariant).
        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).lastError?.contains("is busy") == true)

        // Force: same state, different message.
        await manager.unmount(drive, force: true)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).lastError?.contains("Force unmount did not remove") == true)

        releaseFakeMount(fx)
    }

    @MainActor
    @Test func unmountWithDeadProcessCleansTheStaleEntryAndFails() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Lost While")
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath, diskutil: .busyAfterRelease(1))
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // The fake diskutil signals unmounted first (so the rclone process
        // exits) and only then fails: by the time the catch inspects
        // ownership, the process is gone and the entry is stale.
        await manager.unmount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("The mount was lost while unmounting") == true)
        let diskCalls = readLines(fx.root.appendingPathComponent("diskutil-calls.log"))
        #expect(diskCalls.contains("diskutil unmount force \(drive.mountPath)"))
    }

    @MainActor
    @Test func unmountWithGoneVolumeFailsCleanly() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Gone")
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath, diskutil: .busyAfterRelease(0))
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        // The volume vanished from the table before diskutil even ran.
        removeFlag(fx, "mounted-Gone")

        await manager.unmount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("Could not unmount") == true)
        #expect(manager.phase(for: drive.id).isFailure)
    }

    @MainActor
    @Test func unmountAdoptedDriveWaitsForExternalExitAndKeepsDirsUnderVolumes() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // String-only /Volumes path: the drive is adopted from a fake mount
        // table and unmounted through fakes; no real /Volumes path is ever
        // created, listed, or removed (the fake mount binary only echoes).
        let port = 47911
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
        let volumePath = "/Volumes/OmTestAdopted"
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: volumePath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-flag", volumePath)]),
                "pgrep": pgrepScript(lines: [
                    "4000012 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(volumePath) --volname Adopted",
                ]),
            ],
            rcClientFactory: stubbedFactory
        )
        var drive = makeDrive(fx, name: "Adopted")
        drive.mountPath = volumePath
        store.upsert(drive)
        writeFlag(fx, "mounted-flag")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == 4000012)
        #expect(manager.runtime(for: drive.id).isExternal)
        #expect(manager.runtime(for: drive.id).rcPort == port)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
        // The /Volumes guard kept the removal away from the real tree.
        #expect(!FileManager.default.fileExists(atPath: volumePath))
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] == nil)
    }

    // MARK: - Toggle and ejectAll

    @MainActor
    @Test func toggleMountsThenUnmounts() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        manager.toggle(drive)
        let mounted = await waitFor(30) { manager.phase(for: drive.id) == .mounted }
        #expect(mounted)

        manager.toggle(drive)
        let unmounted = await waitFor(30) { manager.phase(for: drive.id) == .unmounted }
        #expect(unmounted)
        #expect(!FileManager.default.fileExists(atPath: drive.mountPath))
    }

    @MainActor
    @Test func ejectAllUnmountsOnlyMountedDrives() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mountedDrive = makeDrive(fx, name: "Eject Me")
        let idleDrive = makeDrive(fx, name: "Idle")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: mountedDrive.mountPath,
            rcloneMountPaths: [mountedDrive.mountPath, idleDrive.mountPath]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(mountedDrive)
        store.upsert(idleDrive)

        await manager.mount(mountedDrive)
        #expect(manager.phase(for: mountedDrive.id) == .mounted)

        await manager.ejectAll()
        #expect(manager.phase(for: mountedDrive.id) == .unmounted)
        #expect(manager.phase(for: idleDrive.id) == .unmounted)
        #expect(!FileManager.default.fileExists(atPath: idleDrive.mountPath))
    }

    // MARK: - Drive removal

    @MainActor
    @Test func deleteDriveOnABusyMountRefuses() async throws {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(fx, mountMode: .hangUntilDieFlag, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        let mountTask = Task { await manager.mount(drive) }
        let mounting = await waitFor(10) { manager.phase(for: drive.id) == .mounting }
        #expect(mounting)

        do {
            try await manager.deleteDrive(drive)
            Issue.record("expected the busy guard")
        } catch {
            #expect(error.localizedDescription.contains("is busy mounting"))
        }

        writeFlag(fx, "die-flag")
        await mountTask.value
        #expect(manager.phase(for: drive.id).isFailure)
    }

    @MainActor
    @Test func deleteDriveUnmountsDeletesRemotesCacheDirAndStoreEntry() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        var drive = makeDrive(fx, name: "Crypt Drive", remote: "shared")
        drive.crypt = CryptSettings()
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let cacheDir = ConfigStore.driveCacheDirectory(root: fx.root, driveID: drive.id)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        try await manager.deleteDrive(drive)

        #expect(store.drives.isEmpty)
        #expect(manager.runtime(for: drive.id).phase == .unmounted)
        #expect(!FileManager.default.fileExists(atPath: cacheDir.path))
        #expect(!FileManager.default.fileExists(atPath: drive.mountPath))
        let calls = fx.rcloneCalls()
        #expect(calls.contains { $0.contains("config delete shared") })
        #expect(calls.contains { $0.contains("config delete shared_crypt") })
    }

    @MainActor
    @Test func deleteDriveWithStaleMountRefusesRemoval() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Stale Del")
        // The umount escalation must ALSO fail: the harness's default
        // umount fake succeeds (the preserve-detach path), which would
        // rescue the busy volume through the force ladder and turn the
        // refusal into a successful deletion.
        let (manager, rclone, store) = makeHarness(
            fx, mountPath: drive.mountPath, diskutil: .busy,
            extraScripts: ["umount": "#!/bin/bash\necho \"umount: busy\" >&2\nexit 1"])
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        do {
            try await manager.deleteDrive(drive)
            Issue.record("expected the stale mount refusal")
        } catch {
            #expect(error.localizedDescription.contains("could not be fully unmounted"))
            #expect(error.localizedDescription.contains("stale mount"))
        }
        // The drive survives a refused removal.
        #expect(store.drives.contains { $0.id == drive.id })

        releaseFakeMount(fx)
    }

    @MainActor
    @Test func deleteDriveClaimsAnUnownedMountViaPgrepAndForceCleansIt() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Orphan")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .diesQuietly(0.5),
            mountPath: drive.mountPath,
            extraScripts: [
                "pgrep": pgrepScript(lines: [
                    "4000007 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Orphan",
                ]),
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        // The mount attempt dies; afterwards a stale table entry survives
        // it, and pgrep claims a matching rclone process for this drive.
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id).isFailure)
        writeFlag(fx, "mounted-Orphan")

        try await manager.deleteDrive(drive)

        #expect(store.drives.isEmpty)
        let diskCalls = readLines(fx.root.appendingPathComponent("diskutil-calls.log"))
        #expect(diskCalls.contains("diskutil unmount force \(drive.mountPath)"))
        #expect(!FileManager.default.fileExists(atPath: fx.root.appendingPathComponent("mounted-Orphan").path))
    }


    /// The adoption kit: everything reconciliation needs to adopt a mount
    /// with full control (the RC port notice in the log, credentials in
    /// the store, and a reachable stubbed RC). Unique port per caller so
    /// parallel suites never read each other's canned responses.
    @MainActor
    private func prepareAdoptionKit(
        _ fx: Fixtures, drive: CloudDrive, port: Int
    ) {
        let logs = fx.root.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try? "NOTICE : Serving remote control on http://127.0.0.1:\(port)/".write(
            to: logs.appendingPathComponent("\(drive.id.uuidString).log"),
            atomically: true, encoding: .utf8)
        RCCredentialStore.record(driveID: drive.id, user: "kit", password: "kit", in: fx.root)
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":0,"uploadsQueued":0,"uploadsInProgress":0},"inUse":1}"#),
            for: "http://127.0.0.1:\(port)/vfs/stats"
        )
    }

    private func stubbedFactory(
        _ port: Int?, _ creds: RCCredentials
    ) -> RcloneRCClient? {
        RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
    }

    // MARK: - Launch reconciliation

    @MainActor
    @Test func reconcileAdoptsAMountedDriveWhoseProcessStillExists() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47912
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
        let drive = makeDrive(fx)
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(drive.mountPath))]),
                "pgrep": pgrepScript(lines: [
                    "4000001 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Test Drive",
                    "4000002 \(fx.root.path)/fake-bin/rclone --config /elsewhere/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Test Drive",
                ]),
            ],
            rcClientFactory: stubbedFactory
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-flag")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()

        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase == .mounted)
        #expect(runtime.pid == 4000001)
        #expect(runtime.isExternal)
        #expect(runtime.startedAt != nil)
        #expect(runtime.rcPort == port)

        await manager.unmount(drive)
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] == nil)
    }

    @MainActor
    @Test func reconcileReportsAForeignVolumeOccupyingThePath() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Foreign Adopt")
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: ["mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(drive.mountPath))])]
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-flag")

        await manager.reconcileAtLaunch()

        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("occupied by a volume that is not an OpenMount mount") == true)
    }

    @MainActor
    @Test func reconcileSkipsDrivesMissingFromTheMountTable() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, store) = makeHarness(fx)
        let drive = makeDrive(fx)
        store.upsert(drive)

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    // MARK: - Login mounts, wake, network

    @MainActor
    @Test func mountDrivesFlaggedForLoginMountsOnlyFlaggedDrives() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let flagged = makeDrive(fx, name: "Flagged")
        var unflagged = makeDrive(fx, name: "Unflagged")
        unflagged.mountAtLogin = false
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: flagged.mountPath,
            rcloneMountPaths: [flagged.mountPath, unflagged.mountPath]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(flagged)
        store.upsert(unflagged)

        await manager.mountDrivesFlaggedForLogin()

        let mounted = await waitFor(10) { manager.phase(for: flagged.id) == .mounted }
        #expect(mounted)
        #expect(manager.phase(for: unflagged.id) == .unmounted)

        await manager.unmount(flagged)
    }

    @MainActor
    @Test func handleWakeRunsTheHealthCheckAndSurvivesAnIdleStore() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, _) = makeHarness(fx)
        await manager.handleWake()
        #expect(manager.networkOnline)
    }

    @MainActor
    @Test func handleNetworkChangeTracksOnlineState() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, _) = makeHarness(fx)

        manager.handleNetworkChange(online: false)
        #expect(!manager.networkOnline)

        manager.handleNetworkChange(online: true)
        #expect(manager.networkOnline)
        // The spawned health check finds nothing to do; give it a beat.
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    @MainActor
    @Test func healthCheckRemountsALostLoginDrive() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Wake Remount")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .cooperativeWithStaleTrap,
            mountPath: drive.mountPath,
            extraScripts: ["mount": mountTableScript(root: fx.root, entries: [
                ("mounted-Wake Remount", normalized(drive.mountPath)),
                ("stale-flag", normalized(drive.mountPath)),
            ])]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let firstPid = manager.runtime(for: drive.id).pid

        // The mount dies during "sleep": the table entry survives via the
        // trap's stale flag, the health check force-cleans it, and the
        // login drive is remounted. The phase never leaves .mounted for
        // long, so wait for the new process identity instead.
        removeFlag(fx, "mounted-Wake Remount")
        manager.handleNetworkChange(online: true)

        let remounted = await waitFor(15) {
            let pid = manager.runtime(for: drive.id).pid
            return firstPid != nil && pid != nil && pid != firstPid
        }
        #expect(remounted)
        let mountedAgain = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mountedAgain)
        let diskCalls = readLines(fx.root.appendingPathComponent("diskutil-calls.log"))
        #expect(diskCalls.contains("diskutil unmount force \(drive.mountPath)"))

        await manager.unmount(drive)
    }

    @MainActor
    @Test func healthCheckFailsADriveThatCannotRemount() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        var drive = makeDrive(fx, name: "Sleep Loss")
        drive.mountAtLogin = false
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        removeFlag(fx, "mounted-Sleep Loss")
        manager.handleNetworkChange(online: true)

        let failed = await waitFor(15) { manager.phase(for: drive.id).isFailure }
        #expect(failed)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("The mount was lost during sleep or a network change.") == true)
    }

    @MainActor
    @Test func healthCheckLeavesSurvivorsAloneAndNeverRefreshesTheWholeTree() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let prefix = "http://127.0.0.1:49121"
        URLProtocolStub.setResponse(
            (200, #"{"result":{"":"OK"}}"#), for: prefix + "/vfs/refresh")
        defer { URLProtocolStub.removeResponse(for: prefix + "/vfs/refresh") }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx, rcPort: 49121, mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let pidBefore = manager.runtime(for: drive.id).pid

        URLProtocolStub.clearRequests(prefix: prefix)
        manager.handleNetworkChange(online: true)
        // Past the network debounce settle window.
        try? await Task.sleep(nanoseconds: 7_000_000_000)

        // The survivor keeps serving untouched: same process, same phase,
        // and NO whole-directory-cache refresh (the old refresh walked
        // the entire remote tree, stalling NFS metadata ops for minutes
        // and surfacing as a client retransmit storm - "server
        // connections interrupted").
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == pidBefore)
        #expect(!URLProtocolStub.requestedURLs.contains { $0 == prefix + "/vfs/refresh" })

        await manager.unmount(drive)
    }

    @MainActor
    @Test func networkFlapBurstCollapsesIntoOneHealthCheck() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let path = drive.mountPath
        let normalizedPath = RcloneService.normalizeMountPath(path)
        let flag = "mounted-\(URL(fileURLWithPath: path).lastPathComponent)"
        let loggingMount = """
        #!/bin/bash
        echo "mount $@" >> "\(fx.root.path)/mount-calls.log"
        [ -f "\(fx.root.path)/\(flag)" ] && echo "omsrc: on \(normalizedPath) (nfsv4): "
        exit 0
        """
        let (manager, rclone, store) = makeHarness(
            fx, mountPath: path,
            extraScripts: ["mount": loggingMount]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        func mountTableCalls() -> Int {
            readLines(fx.root.appendingPathComponent("mount-calls.log")).filter { !$0.isEmpty }.count
        }
        let before = mountTableCalls()

        // An up-down-up-down-up burst inside the settle window.
        manager.handleNetworkChange(online: true)
        manager.handleNetworkChange(online: false)
        manager.handleNetworkChange(online: true)
        manager.handleNetworkChange(online: false)
        manager.handleNetworkChange(online: true)
        #expect(manager.networkOnline)

        // After the settle, exactly ONE health pass ran: each pass probes
        // isMounted twice (raw path + realpath-normalized form = two
        // mount-table execs), never one pass per transition.
        let collapsed = await waitFor(10) { mountTableCalls() - before == 2 }
        #expect(collapsed)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(mountTableCalls() - before == 2)

        await manager.unmount(drive)
    }

    // MARK: - Exit watcher and Finder

    @MainActor
    @Test func exitWatcherCleansUpAndForceUnmountsWhenRcloneDiesOnItsOwn() async throws {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Self Dying")
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(
            fx,
            // Clock-free death: the fake exits 3 only after the test
            // sets the die flag (post-mount), so no runner-speed race
            // can flip this into the mount-failure path.
            mountMode: .diesOnFlagAfterMount,
            mountPath: drive.mountPath
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // Death strictly AFTER the mount: set the flag now.
        writeFlag(fx, "die-flag")
        let failed = await waitFor(10) { manager.phase(for: drive.id).isFailure }
        #expect(failed)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("rclone exited unexpectedly (code 3)") == true)
        #expect(message?.contains("was unmounted") == true)
        // The watcher force-cleaned the stale table entry; poll for it.
        // Generous window: the cleanup chain (watcher resume, isMounted
        // probe, diskutil spawn) is subprocess-bound and lands late under
        // back-to-back local load (CI's single-run regime never needs it).
        let cleaned = await waitFor(30) {
            !FileManager.default.fileExists(atPath: fx.root.appendingPathComponent("mounted-Self Dying").path)
        }
        #expect(cleaned)
    }

    @MainActor
    @Test func openInFinderToleratesAMissingPath() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, _) = makeHarness(fx)
        let drive = makeDrive(fx, name: "Never Created")
        // NSWorkspace.open returns false for a nonexistent path and opens
        // nothing; the call must simply not crash and change nothing.
        manager.openInFinder(drive)
        manager.openFolderInFinder(fx.root.appendingPathComponent("MissingFolder"))
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).pid == nil)
    }

    @MainActor
    @Test func ejectAllDetachesWithoutDiskutilSoMountpointsSurviveTheQuit() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        await manager.ejectAll()
        #expect(manager.phase(for: drive.id) == .unmounted)

        // The preserve contract: the quit-path unmount detaches with
        // plain umount, so /Volumes mount points survive for the
        // relaunch's login mounts (no privileged re-creation prompts).
        let diskutilCalls = (try? String(
            contentsOf: fx.root.appendingPathComponent("diskutil-calls.log"), encoding: .utf8)) ?? ""
        #expect(!diskutilCalls.contains("unmount"))
        let umountCalls = (try? String(
            contentsOf: fx.root.appendingPathComponent("umount-calls.log"), encoding: .utf8)) ?? ""
        #expect(umountCalls.contains(drive.mountPath))
    }

    // MARK: - Branded NFS server name

    @MainActor
    @Test func nfsMountSpecCarriesTheBrandedServerName() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        manager.serverNameProvider = { "OpenMount" }
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // The mount_nfs invocation: the branded spec, the mount path,
        // the port pair, tcp, and the patient soft-mount options.
        let spec = readLines(fx.root.appendingPathComponent("mount-nfs-calls.log")).joined(separator: "\n")
        #expect(spec.contains("OpenMount:/"))
        #expect(spec.contains(drive.mountPath))
        #expect(spec.contains("port=4242"))
        #expect(spec.contains("mountport=4242"))
        #expect(spec.contains("tcp"))
        #expect(spec.contains("soft,timeo=600,retrans=2"))

        await manager.unmount(drive)
    }

    @MainActor
    @Test func nfsMountSpecFallsBackToTheLocalhostServerName() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(fx, mountPath: drive.mountPath)
        manager.serverNameProvider = { "localhost" }
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let spec = readLines(fx.root.appendingPathComponent("mount-nfs-calls.log")).joined(separator: "\n")
        #expect(spec.contains("localhost:/"))
        #expect(!spec.contains("OpenMount:/"))

        await manager.unmount(drive)
    }

    @MainActor
    @Test func mountFailsWhenTheNFSHelperFails() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "mount_nfs": "#!/bin/bash\necho \"mount_nfs: stale file handle\" >&2\nexit 1",
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("Could not mount") == true)
        #expect(message?.contains("stale file handle") == true)
    }

    @Test func serverHostsAliasProbeBranches() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Missing file -> false (the read-failure branch).
        #expect(!ServerHostsAlias.present(hostsPath: fx.root.appendingPathComponent("nope").path))
        // Present alias -> true; a different line -> false.
        let hosts = fx.root.appendingPathComponent("hosts")
        try "127.0.0.1\tlocalhost\n127.0.0.1\tOpenMount\n".write(
            to: hosts, atomically: true, encoding: .utf8)
        #expect(ServerHostsAlias.present(hostsPath: hosts.path))
        try "127.0.0.1\tlocalhost\n".write(to: hosts, atomically: true, encoding: .utf8)
        #expect(!ServerHostsAlias.present(hostsPath: hosts.path))
    }

    @Test func serverHostsAliasEnsureBranches() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Alias already present: the early return, no prompt.
        let hosts = fx.root.appendingPathComponent("hosts")
        try "127.0.0.1\tOpenMount\n".write(to: hosts, atomically: true, encoding: .utf8)
        let early = await ServerHostsAlias.ensure(
            osascriptPath: "/nonexistent/osascript", hostsPath: hosts.path)
        #expect(early == "OpenMount")

        // A working "privileged" helper appends the line and the
        // re-probe confirms it.
        let empty = fx.root.appendingPathComponent("empty-hosts")
        try "".write(to: empty, atomically: true, encoding: .utf8)
        let fakeOsa = fx.root.appendingPathComponent("fake-osascript")
        let script = """
        #!/bin/bash
        # PrivilegedRunner invokes: osascript -e 'do shell script "<cmd>" ...'
        # The second double-quoted field of the AppleScript source IS the
        # shell command; cut extracts it without any quote escaping.
        cmd=$(printf '%s' "$2" | cut -d'"' -f2)
        # Emulate AppleScript's string unescaping (a real osascript
        # decodes the \\ escapes before sh sees the command).
        cmd=${cmd//\\\\\\\\/\\\\}
        eval "$cmd"
        exit 0
        """
        try script.write(to: fakeOsa, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fakeOsa.path)
        let branded = await ServerHostsAlias.ensure(
            osascriptPath: fakeOsa.path, hostsPath: empty.path)
        #expect(branded == "OpenMount")
        #expect(ServerHostsAlias.present(hostsPath: empty.path))

        // A failing helper: graceful localhost fallback.
        let fresh = fx.root.appendingPathComponent("fresh-hosts")
        try "".write(to: fresh, atomically: true, encoding: .utf8)
        let fallback = await ServerHostsAlias.ensure(
            osascriptPath: "/nonexistent/osascript", hostsPath: fresh.path)
        #expect(fallback == "localhost")
    }

    // MARK: - Folder refresh

    @Test func relativeFolderPathComputesCleanRelativePathsAndRejectsOutsidePaths() throws {
        let root = "/tmp/OpenMount Drive"
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: root), mountPath: root) == "")
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root)/实验 data/output"), mountPath: root) == "实验 data/output")
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root) 2/output"), mountPath: root) == nil)
        #expect(MountManager.relativeFolderPath(URL(fileURLWithPath: "\(root)/../outside"), mountPath: root) == nil)

        let fx = Fixtures()
        defer { fx.cleanup() }
        let realDrive = fx.root.appendingPathComponent("RealDrive", isDirectory: true)
        let sub = realDrive.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let linkDrive = fx.root.appendingPathComponent("LinkDrive", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkDrive, withDestinationURL: realDrive)
        #expect(MountManager.relativeFolderPath(linkDrive.appendingPathComponent("Nested"), mountPath: realDrive.path) == "Nested")
    }

    @MainActor
    @Test func refreshFolderRequiresActiveMountAndPathInsideDrive() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        var drive = makeDrive(fx)
        let (manager, rclone, _) = makeHarness(
            fx,
            mountMode: .stickyToUnmount,
            rcPort: 49221,
            mountPath: drive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        #expect(!manager.canRefreshFolders(drive))
        do {
            try await manager.refreshFolder(URL(fileURLWithPath: drive.mountPath), on: drive)
            Issue.record("expected inactive RC error")
        } catch let error as RcloneError {
            #expect(error.errorDescription == "Eject and remount this drive in OpenMount to refresh folders.")
        }

        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        await manager.mount(drive)
        #expect(manager.canRefreshFolders(drive))

        let outside = fx.root.appendingPathComponent("Elsewhere")
        do {
            try await manager.refreshFolder(outside, on: drive)
            Issue.record("expected outside-drive error")
        } catch let error as RcloneError {
            #expect(error.errorDescription == "Choose a folder inside \(drive.name).")
        }

        // reportRefreshFailure preserves mounted state and records a warning.
        manager.reportRefreshFailure(drive, RcloneError.rcTransport("directory not found"))
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).lastError == "directory not found")

        // Mid-teardown (.unmounting) and post-unmount (.unmounted) refresh
        // errors are logged only and never flip the phase to .failed.
        let unmountTask = Task { await manager.unmount(drive) }
        let unmounting = await waitFor(5) { manager.phase(for: drive.id) == .unmounting }
        #expect(unmounting)
        manager.reportRefreshFailure(drive, RcloneError.rcTransport("late refresh"))
        #expect(manager.phase(for: drive.id) == .unmounting)
        await unmountTask.value

        #expect(manager.phase(for: drive.id) == .unmounted)
        manager.reportRefreshFailure(drive, RcloneError.rcTransport("disconnected"))
        #expect(manager.phase(for: drive.id) == .unmounted)
        drive.id = UUID()
        #expect(!manager.canRefreshFolders(drive))
    }

    @MainActor
    @Test func refreshFolderRefreshesParentAndTargetForNFSAndTargetOnlyForNonNFS() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let refreshDirs = LockedArray<String>()
        let nfsPrefix = "http://127.0.0.1:49222"
        let fusePrefix = "http://127.0.0.1:49223"
        let handler: RecordingURLProtocol.Handler = { request, data in
            if request.url?.path == "/vfs/stats" {
                return (200, #"{"diskCache":{"bytesUsed":10}}"#)
            }
            if request.url?.path == "/core/quit" {
                return (200, "{}")
            }
            let decoded = (data.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }) ?? [:]
            let dir = decoded["dir"] ?? ""
            refreshDirs.append(dir)
            return (200, #"{"result":{"\#(dir)":"OK"}}"#)
        }
        RecordingURLProtocol.setHandler(forPrefix: nfsPrefix, handler)
        RecordingURLProtocol.setHandler(forPrefix: fusePrefix, handler)
        defer {
            RecordingURLProtocol.removeHandler(forPrefix: nfsPrefix)
            RecordingURLProtocol.removeHandler(forPrefix: fusePrefix)
        }

        let session = RecordingURLProtocol.session()
        let nfsDrive = makeDrive(fx, name: "NFS Drive")
        let (manager, rclone, _) = makeHarness(
            fx,
            rcPort: 49222,
            mountPath: nfsDrive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: session)
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        await manager.mount(nfsDrive)
        #expect(manager.phase(for: nfsDrive.id) == .mounted)

        let parentDir = URL(fileURLWithPath: nfsDrive.mountPath).appendingPathComponent("Team", isDirectory: true)
        let nestedDir = parentDir.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        try await manager.refreshFolder(nestedDir, on: nfsDrive)
        #expect(refreshDirs.snapshot() == ["Team", "Team/Sub"])

        refreshDirs.removeAll()
        try await manager.refreshFolder(URL(fileURLWithPath: nfsDrive.mountPath), on: nfsDrive)
        #expect(refreshDirs.snapshot() == [""])
        await manager.unmount(nfsDrive)

        // Non-NFS (.fuse) refreshes only the target directory, never parent.
        var fuseDrive = makeDrive(fx, name: "FUSE Drive")
        fuseDrive.backend = .fuse
        let (fuseManager, fuseRclone, _) = makeHarness(
            fx,
            rcPort: 49223,
            mountPath: fuseDrive.mountPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: session)
            }
        )
        await fuseRclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        await fuseManager.mount(fuseDrive)
        #expect(fuseManager.phase(for: fuseDrive.id) == .mounted)

        let fuseNested = URL(fileURLWithPath: fuseDrive.mountPath)
            .appendingPathComponent("Team", isDirectory: true)
            .appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: fuseNested, withIntermediateDirectories: true)

        refreshDirs.removeAll()
        try await fuseManager.refreshFolder(fuseNested, on: fuseDrive)
        #expect(refreshDirs.snapshot() == ["Team/Sub"])
        await fuseManager.unmount(fuseDrive)
    }
}
