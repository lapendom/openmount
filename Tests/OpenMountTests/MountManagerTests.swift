// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import SwiftUI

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
            #"  *" config delete"*)"#,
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
    /// by the caller so isMounted matches. Always exits 0 like the real
    /// /sbin/mount when listing: without the explicit exit, bash's
    /// last-command semantics make a missing final flag exit 1, which
    /// reads as a failed probe rather than an empty table.
    private func mountTableScript(root: URL, entries: [(flag: String, mountPoint: String)]) -> String {
        var lines = ["#!/bin/bash"]
        for entry in entries {
            lines.append(#"[ -f "\#(root.path)/\#(entry.flag)" ] && echo "omsrc: on \#(entry.mountPoint) (nfsv4): ""#)
        }
        lines.append("exit 0")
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
        rcClientFactory: ((Int?, RCCredentials) -> RcloneRCClient?)? = nil,
        offersFuseEngine: Bool = Brand.offersFuseEngine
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
        let deps = DependencyManager(directory: fx.root, binaries: binaries, session: StubbedSession.make(), offersFuseEngine: offersFuseEngine)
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
        let drive = makeDrive(fx)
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
    @Test func busyUnmountRestoresTheStatsPollerOnTheStillMountedDrive() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 49301
        let prefix = "http://127.0.0.1:\(port)"
        // Mutable pending count, read by the stats handler.
        let pending = LockedArray<Int>()
        pending.append(1)
        RecordingURLProtocol.setHandler(forPrefix: prefix) { request, _ in
            if request.url?.path == "/vfs/stats" {
                let n = pending.snapshot().last ?? 0
                return (200, #"{"diskCache":{"uploadsQueued":\#(n),"bytesUsed":100}}"#)
            }
            if request.url?.path == "/core/quit" {
                return (200, "{}")
            }
            return (500, "unexpected \(request.url?.path ?? "")")
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: prefix) }

        let session = RecordingURLProtocol.session()
        let drive = makeDrive(fx, name: "Busy Stats")
        let (manager, rclone, store) = makeHarness(
            fx,
            rcPort: port,
            mountPath: drive.mountPath,
            diskutil: .succeedsButKeepsFlags,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: session)
            }
        )
        manager.statsPollIntervalNanoseconds = 50_000_000
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        // The poller's first tick is immediate: the count is visible.
        #expect(await waitFor { manager.runtime(for: drive.id).uploadsPending == 1 })

        // Hold the drain (.unmounting with pending=1) long enough that
        // the fast poller (50 ms) wakes inside the non-mounted phase and
        // exits - that is the production defect path: any unmount
        // attempt parks the phase in .unmounting, which the poller
        // treats as terminal.
        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 10) }
        #expect(await waitFor { manager.phase(for: drive.id) == .unmounting })
        try? await Task.sleep(nanoseconds: 400_000_000)
        // Release the drain; the unmount proceeds and fails busy (the
        // fake mount table keeps its flags).
        pending.removeAll()
        pending.append(0)
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).lastError?.contains("is busy") == true)

        // The restored drive must poll again: the count moves to the
        // new value (the reinstalled poller's first tick is immediate).
        // Without the busy-restore reinstall this stays nil for the
        // rest of the session: the unmount nil'd it and no poller runs.
        pending.removeAll()
        pending.append(2)
        let restored = await waitFor(30) { manager.runtime(for: drive.id).uploadsPending == 2 }
        #expect(restored)
        releaseFakeMount(fx)
    }

    @MainActor
    @Test func remountAfterMountLossClearsTheDeadSessionsStatsObservations() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 49302
        let prefix = "http://127.0.0.1:\(port)"
        // Stats succeed for the original mount, fail after the loss (a
        // down transport means nothing re-populates the fields).
        let statsUp = LockedArray<Bool>()
        statsUp.append(true)
        RecordingURLProtocol.setHandler(forPrefix: prefix) { request, _ in
            if request.url?.path == "/vfs/stats" {
                if statsUp.snapshot().last ?? false {
                    return (200, #"{"diskCache":{"bytesUsed":100}}"#)
                }
                return (500, "stats down")
            }
            if request.url?.path == "/core/quit" {
                return (200, "{}")
            }
            return (500, "unexpected \(request.url?.path ?? "")")
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: prefix) }

        let session = RecordingURLProtocol.session()
        let drive = makeDrive(fx, name: "Stale Stats")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .cooperativeWithStaleTrap,
            rcPort: port,
            mountPath: drive.mountPath,
            extraScripts: ["mount": mountTableScript(root: fx.root, entries: [
                ("mounted-Stale Stats", normalized(drive.mountPath)),
                ("stale-flag", normalized(drive.mountPath)),
            ])],
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: session)
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(await waitFor { manager.runtime(for: drive.id).cacheBytes == 100 })
        let firstPid = manager.runtime(for: drive.id).pid

        // The mount dies during "sleep" (the stale trap keeps the table
        // entry; the health check force-cleans and remounts). The RC
        // transport is down on the remount: without a mount-start clear
        // the dead session's cache figure renders on the fresh mount -
        // the health-check reset clears only phase/pid/rcPort.
        removeFlag(fx, "mounted-Stale Stats")
        statsUp.removeAll()
        statsUp.append(false)
        manager.handleNetworkChange(online: true)

        let remounted = await waitFor(15) {
            let pid = manager.runtime(for: drive.id).pid
            return firstPid != nil && pid != nil && pid != firstPid
        }
        #expect(remounted)
        let mountedAgain = await waitFor(10) { manager.phase(for: drive.id) == .mounted }
        #expect(mountedAgain)
        #expect(manager.runtime(for: drive.id).cacheBytes == nil)
        #expect(manager.runtime(for: drive.id).uploadsPending == nil)

        await manager.unmount(drive)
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
        var drive = makeDrive(fx, name: "Adopted")
        drive.mountPath = volumePath
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: volumePath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-flag", volumePath)]),
                "pgrep": pgrepScript(lines: [
                    "4000012 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(volumePath) --volname Adopted --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: stubbedFactory
        )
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
                    "4000007 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Orphan --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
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
                    "4000001 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Test Drive --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                    "4000002 \(fx.root.path)/fake-bin/rclone --config /elsewhere/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Test Drive --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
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
        #expect(runtime.rcPort == port)
        // Adoption must set the backend like a spawned mount does: the
        // engine tag renders from it and refreshFolder's NFS branch
        // reads it (the NFS parent-refresh leg).
        #expect(runtime.backend == drive.backend.resolved)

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
        // Generous window: installExitWatcher runs the full subprocess-bound
        // cleanup chain (rclone exit, isMounted probe, force diskutil unmount)
        // BEFORE setFailed flips phase.isFailure, which can land late under load.
        writeFlag(fx, "die-flag")
        let failed = await waitFor(30) { manager.phase(for: drive.id).isFailure }
        #expect(failed)
        let message = failedMessage(manager.phase(for: drive.id))
        #expect(message?.contains("rclone exited unexpectedly (code 3)") == true)
        #expect(message?.contains("was unmounted") == true)
        // The force-unmount subprocess is part of the watcher's cleanup
        // chain; its removal of the stale mount-table flag can land a
        // beat after isFailure is observable under runner load, so wait
        // for it (bounded) exactly like the failure wait above rather
        // than demanding same-instant completion.
        let cleaned = await waitFor(30) {
            !FileManager.default.fileExists(
                atPath: fx.root.appendingPathComponent("mounted-Self Dying").path
            )
        }
        #expect(cleaned)
    }

    @MainActor
    @Test func exitWatcherCleansUpEvenWhenTheMountTableCannotBeRead() async throws {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Blind Probe")
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .diesOnFlagAfterMount,
            mountPath: drive.mountPath,
            // The probe answers during the mount leg, then turns
            // untrustworthy once the drive dies (spawn failure or
            // non-zero exit under runner load - the observed CI flake
            // shape). The watcher's cleanup gate must not read that
            // as "not mounted": the stale entry gets the force-unmount
            // attempt regardless, or a dead server's volume hangs
            // with no cleanup path left.
            extraScripts: [
                "mount": [
                    "#!/bin/bash",
                    #"[ -f "\#(fx.root.path)/die-flag" ] && exit 1"#,
                    #"[ -f "\#(fx.root.path)/mounted-Blind Probe" ] && echo "omsrc: on \#(normalized(drive.mountPath)) (nfsv4): ""#,
                    "exit 0",
                ].joined(separator: "\n") + "\n"
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        writeFlag(fx, "die-flag")
        let failed = await waitFor(30) { manager.phase(for: drive.id).isFailure }
        #expect(failed)
        let cleaned = await waitFor(30) {
            !FileManager.default.fileExists(
                atPath: fx.root.appendingPathComponent("mounted-Blind Probe").path
            )
        }
        #expect(cleaned)
    }

    @MainActor
    @Test func exitWatcherCleansUpWhenTheMountTableAnswersLate() async throws {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Late Answer")
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .diesOnFlagAfterMount,
            mountPath: drive.mountPath,
            // After the drive dies, the probe's output arrives from an
            // inherited fd AFTER the probe process itself has exited
            // (a detached grandchild holding the pipe write end - the
            // exact case waitForEOF's bounded drain exists for). The
            // watcher task must still be uncancelled to collect it: a
            // self-cancelled task aborts the drain on its first 5 ms
            // poll and reads an empty-but-successful probe as "nothing
            // mounted", skipping the cleanup - the mechanism behind
            // the exit-watcher flake (gate review finding 1).
            extraScripts: [
                "mount": [
                    "#!/bin/bash",
                    #"if [ ! -f "\#(fx.root.path)/die-flag" ]; then"#,
                    #"  [ -f "\#(fx.root.path)/mounted-Late Answer" ] && echo "omsrc: on \#(normalized(drive.mountPath)) (nfsv4): ""#,
                    "  exit 0",
                    "fi",
                    #"( sleep 0.5; [ -f "\#(fx.root.path)/mounted-Late Answer" ] && echo "omsrc: on \#(normalized(drive.mountPath)) (nfsv4): " ) &"#,
                    "exit 0",
                ].joined(separator: "\n") + "\n"
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        writeFlag(fx, "die-flag")
        let failed = await waitFor(30) { manager.phase(for: drive.id).isFailure }
        #expect(failed)
        let cleaned = await waitFor(30) {
            !FileManager.default.fileExists(
                atPath: fx.root.appendingPathComponent("mounted-Late Answer").path
            )
        }
        #expect(cleaned)
    }

    @MainActor
    @Test func exitWatcherCleanupYieldsToARemount() async throws {
        var fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Remount Race")
        fx.killsLeakedProcessesOnCleanup = true
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .diesOnFlagAfterMount,
            mountPath: drive.mountPath,
            // After the drive dies, the watcher's mount-table probe
            // answers slowly (a loaded machine's shape). The user
            // clears the dead mount and remounts inside that window:
            // a NEW server owns the drive and the NEW mount is live
            // when the probe finally answers. The watcher's cleanup
            // must yield to it - the force-unmount and the setFailed
            // would otherwise kill the fresh mount and clobber its
            // healthy phase.
            extraScripts: [
                "mount": [
                    "#!/bin/bash",
                    #"if [ ! -f "\#(fx.root.path)/die-flag" ]; then"#,
                    #"  [ -f "\#(fx.root.path)/mounted-Remount Race" ] && echo "omsrc: on \#(normalized(drive.mountPath)) (nfsv4): ""#,
                    "  exit 0",
                    "fi",
                    "sleep 1.5",
                    #"[ -f "\#(fx.root.path)/mounted-Remount Race" ] && echo "omsrc: on \#(normalized(drive.mountPath)) (nfsv4): ""#,
                    "exit 0",
                ].joined(separator: "\n") + "\n"
            ]
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // The server dies; the watcher enters its slow probe.
        writeFlag(fx, "die-flag")
        try? await Task.sleep(nanoseconds: 300_000_000)
        // The fault is gone; the user clears the dead mount and
        // remounts while the watcher's probe is still in flight.
        try? FileManager.default.removeItem(
            atPath: fx.root.appendingPathComponent("die-flag").path)
        await manager.unmount(drive)
        await manager.mount(drive)
        let remounted = await waitFor(15) { manager.phase(for: drive.id) == .mounted }
        #expect(remounted)

        // The probe answers "live" for the NEW mount now. Give the
        // watcher's cleanup every chance to do the wrong thing,
        // then hold it to the invariant: the remount survives.
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(
            FileManager.default.fileExists(
                atPath: fx.root.appendingPathComponent("mounted-Remount Race").path))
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

    @Test func serverHostsAliasFallsBackToLocalhostWithoutSpyWhenPromptsDisallowed() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let empty = fx.root.appendingPathComponent("empty-hosts")
        try "".write(to: empty, atomically: true, encoding: .utf8)
        let marker = fx.root.appendingPathComponent("osascript-ran")
        let spy = fx.root.appendingPathComponent("spy-osascript")
        let script = "#!/bin/bash\ntouch \"\(marker.path)\"\nexit 0\n"
        try script.write(to: spy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: spy.path)

        let name = await ServerHostsAlias.ensure(
            osascriptPath: spy.path,
            hostsPath: empty.path,
            promptsAllowed: false
        )
        #expect(name == "localhost")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor
    @Test func ensureMountPointThrowsNotAllowedWithoutSpyWhenPromptsDisallowed() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let marker = fx.root.appendingPathComponent("osascript-ran")
        let (manager, _, _) = makeHarness(
            fx,
            extraScripts: [
                "osascript": "#!/bin/bash\ntouch \"\(marker.path)\"\nexit 0\n",
            ]
        )
        #expect(manager.promptsForAdministrator == Brand.promptsForAdministrator)
        manager.promptsForAdministrator = false

        let missing = fx.root.appendingPathComponent("missing-parent/Drive").path
        await #expect(throws: PrivilegedError.notAllowed) {
            try await manager.ensureMountPoint(at: missing)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor
    @Test func mountSkipsOsascriptForHostsAliasWhenPromptsDisallowed() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        let marker = fx.root.appendingPathComponent("osascript-ran")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "osascript": "#!/bin/bash\ntouch \"\(marker.path)\"\nexit 0\n",
            ]
        )
        manager.promptsForAdministrator = false
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        await manager.unmount(drive)
    }

    // MARK: - FUSE engine capability

    @MainActor
    @Test func fuseDriveMountsOverNFSWhenFuseEngineOff() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        var drive = makeDrive(fx, name: "Fuse Fallback")
        drive.backend = .fuse
        let (manager, rclone, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            offersFuseEngine: false
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        await manager.mount(drive)

        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase == .mounted)
        #expect(runtime.backend == .nfs)
        let calls = fx.rcloneCalls().dropFirst()
        #expect(calls.contains { $0.contains("serve nfs omremote:") })
        #expect(!calls.contains { $0.contains("mount omremote:") })
        #expect(store.drives.first { $0.id == drive.id }?.backend == .fuse)

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    @MainActor
    @Test func reconcileAtLaunchAdoptsFuseDriveAsNFSWhenFuseEngineOff() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47919
        defer { URLProtocolStub.removeResponse(for: "http://127.0.0.1:\(port)/vfs/stats") }
        var drive = makeDrive(fx, name: "Fuse Adopt")
        drive.backend = .fuse
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(drive.mountPath))]),
                "pgrep": pgrepScript(lines: [
                    "4000011 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Fuse Adopt --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: stubbedFactory,
            offersFuseEngine: false
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-flag")
        prepareAdoptionKit(fx, drive: drive, port: port)

        await manager.reconcileAtLaunch()

        let runtime = manager.runtime(for: drive.id)
        #expect(runtime.phase == .mounted)
        #expect(runtime.isExternal)
        #expect(runtime.backend == .nfs)
        #expect(store.drives.first { $0.id == drive.id }?.backend == .fuse)

        await manager.unmount(drive)
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] == nil)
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
        let unmounting = await waitFor(30) { manager.phase(for: drive.id) == .unmounting }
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

    // MARK: - PR A runtime defect regressions

    private func displayString(_ text: Text) -> String {
        let key = ViewProbe.textString(text)
        if !key.isEmpty { return key }
        for child in Mirror(reflecting: text).children where child.label == "storage" {
            for inner in Mirror(reflecting: child.value).children where inner.label == "verbatim" {
                return inner.value as? String ?? ""
            }
        }
        return key
    }

    private func queueRowTexts(in sheet: QueueSheet) -> [String] {
        let rows = ViewProbe.forEachRows(
            in: sheet.body, data: [TransferEvent].self, id: String.self, as: QueueEventRow.self
        )
        var out: [String] = []
        for row in rows {
            guard let rowView = row as? any View else { continue }
            out += ViewProbe.findAll(rowView.body, of: Text.self).map(displayString)
        }
        return out
    }

    private func appendLog(_ text: String, to file: URL) {
        if let fh = try? FileHandle(forWritingTo: file) {
            fh.seekToEndOfFile()
            fh.write(Data(text.utf8))
            fh.closeFile()
        }
    }

    @MainActor
    @Test func queueSheetShowsLiveLogEventsForSpawnedMountAndDuringDrain() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 49231
        let statsURL = "http://127.0.0.1:\(port)/vfs/stats"
        let quitURL = "http://127.0.0.1:\(port)/core/quit"
        defer {
            URLProtocolStub.removeResponse(for: statsURL)
            URLProtocolStub.removeResponse(for: quitURL)
        }
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":1024,"uploadsQueued":2,"uploadsInProgress":1},"inUse":1}"#),
            for: statsURL
        )
        URLProtocolStub.setResponse((200, "{}"), for: quitURL)

        let drive = makeDrive(fx, name: "Queue Live")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .cooperative,
            rcPort: port,
            mountPath: drive.mountPath,
            rcClientFactory: stubbedFactory
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        let oauth = OAuthService()

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)
        let statsReady = await waitFor(30) { manager.runtime(for: drive.id).uploadsPending == 3 }
        #expect(statsReady)

        // Append real rclone retry + failure lines while mounted.
        let logFile = fx.root.appendingPathComponent("logs/\(drive.id.uuidString).log")
        appendLog(
            "\n2026/12/11 07:30:00 NOTICE: docs/report.bin: Failed to copy: rate limited. Retrying 2/10 in 30s\n" +
            "2026/12/11 07:30:05 ERROR : docs/other.bin: Writeback failed: context canceled\n",
            to: logFile
        )

        // Wait for LogFileTail to ingest the new lines, then tap Show Upload Queue...
        let ingested = await waitFor(30) {
            manager.refreshLogTail(for: drive.id)
            return manager.runtime(for: drive.id).logTail.contains { $0.contains("docs/other.bin") }
        }
        #expect(ingested)

        let row = DriveRow(
            drive: drive,
            runtime: DriveRuntime(phase: .mounted),
            store: store,
            mounts: manager,
            oauth: oauth
        )
        let queueButton = ViewProbe.buttons(in: row.body).first {
            $0.labelText == UIStrings.showUploadQueue.displayString
        }
        #expect(queueButton != nil)
        queueButton?.tap()

        let sheet = row.makeQueueSheet()
        let sheetTexts = ViewProbe.texts(in: sheet.body)
        #expect(sheetTexts.contains("uploading 3"))
        let eventTexts = queueRowTexts(in: sheet)
        #expect(eventTexts.contains("Retrying 2/10 in 30s"))
        #expect(eventTexts.contains("docs/report.bin"))
        #expect(eventTexts.contains("docs/other.bin"))
        #expect(eventTexts.contains("rate limited"))
        #expect(eventTexts.contains("context canceled"))

        // While draining during unmount, new log lines flow into runtime.logTail on drain ticks.
        manager.drainPollIntervalNanoseconds = 50_000_000
        let unmountTask = Task { await manager.unmount(drive, drainDeadline: 30) }
        let draining = await waitFor(30) { manager.phase(for: drive.id) == .unmounting }
        #expect(draining)

        appendLog(
            "2026/12/11 07:30:10 ERROR : docs/drain.bin: Writeback failed: quota exceeded\n",
            to: logFile
        )
        let sawDrainLine = await waitFor(30) {
            manager.runtime(for: drive.id).logTail.contains { $0.contains("docs/drain.bin") }
        }
        #expect(sawDrainLine)
        #expect(queueRowTexts(in: row.makeQueueSheet()).contains("docs/drain.bin"))

        manager.skipUploadDrain(for: drive.id)
        await unmountTask.value
        #expect(manager.phase(for: drive.id) == .unmounted)
        #expect(manager.runtime(for: drive.id).logTail.isEmpty)
    }

    @MainActor
    @Test func queueSheetShowsLogEventsForAdoptedMountOnAdoptionAndRefresh() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 49232
        let statsURL = "http://127.0.0.1:\(port)/vfs/stats"
        let quitURL = "http://127.0.0.1:\(port)/core/quit"
        defer {
            URLProtocolStub.removeResponse(for: statsURL)
            URLProtocolStub.removeResponse(for: quitURL)
        }

        let drive = makeDrive(fx, name: "Adopted Queue")
        let (manager, _, store) = makeHarness(
            fx,
            mountPath: drive.mountPath,
            extraScripts: [
                "mount": mountTableScript(root: fx.root, entries: [("mounted-flag", normalized(drive.mountPath))]),
                "pgrep": pgrepScript(lines: [
                    "4000099 \(fx.root.path)/fake-bin/rclone --config \(fx.root.path)/rclone.conf nfsmount omremote: \(drive.mountPath) --volname Adopted Queue --log-file \(fx.root.path)/logs/\(drive.id.uuidString).log",
                ]),
            ],
            rcClientFactory: stubbedFactory
        )
        store.upsert(drive)
        writeFlag(fx, "mounted-flag")
        prepareAdoptionKit(fx, drive: drive, port: port)
        URLProtocolStub.setResponse((200, "{}"), for: quitURL)

        let logFile = fx.root.appendingPathComponent("logs/\(drive.id.uuidString).log")
        appendLog(
            "\n2026/12/11 07:31:00 NOTICE: adopted/first.bin: Failed to copy: temporary error. Retrying 1/10 in 10s\n",
            to: logFile
        )

        await manager.reconcileAtLaunch()
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).logTail.contains { $0.contains("adopted/first.bin") })

        let oauth = OAuthService()
        let row = DriveRow(
            drive: drive,
            runtime: manager.runtime(for: drive.id),
            store: store,
            mounts: manager,
            oauth: oauth
        )
        #expect(queueRowTexts(in: row.makeQueueSheet()).contains("adopted/first.bin"))

        // Append a post-adoption event and tap Show Upload Queue... to refresh from disk.
        appendLog(
            "2026/12/11 07:31:05 ERROR : adopted/second.bin: Writeback failed: network down\n",
            to: logFile
        )
        let queueButton = ViewProbe.buttons(in: row.body).first {
            $0.labelText == UIStrings.showUploadQueue.displayString
        }
        queueButton?.tap()
        let refreshedEvents = queueRowTexts(in: row.makeQueueSheet())
        #expect(refreshedEvents.contains("adopted/first.bin"))
        #expect(refreshedEvents.contains("adopted/second.bin"))

        await manager.unmount(drive)
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    @MainActor
    @Test func mountingElapsedTimerTicksWhileMountingAndClearsOnFailure() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Tick Mount")
        let (manager, rclone, store) = makeHarness(
            fx,
            mountMode: .hangUntilDieFlag,
            mountPath: drive.mountPath
        )
        manager.mountingTickIntervalNanoseconds = 100_000_000
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)

        let task = Task { await manager.mount(drive) }
        let entered = await waitFor(30) { manager.phase(for: drive.id) == .mounting }
        #expect(entered)
        let initial = manager.runtime(for: drive.id)
        #expect(initial.mountingSince != nil)
        #expect(initial.mountingElapsedSeconds != nil)
        #expect(ViewProbe.texts(in: DriveStatusText(runtime: initial).body).contains(UIStrings.mountingElapsed(initial.mountingElapsedSeconds ?? 0).displayString))

        let ticked = await waitFor(30) {
            guard let elapsed = manager.runtime(for: drive.id).mountingElapsedSeconds else { return false }
            return elapsed >= 1
        }
        #expect(ticked)
        let updated = manager.runtime(for: drive.id)
        let elapsed = updated.mountingElapsedSeconds ?? 0
        #expect(elapsed >= 1)
        #expect(ViewProbe.texts(in: DriveStatusText(runtime: updated).body).contains(UIStrings.mountingElapsed(elapsed).displayString))

        writeFlag(fx, "die-flag")
        await task.value
        #expect(manager.phase(for: drive.id).isFailure)
        #expect(manager.runtime(for: drive.id).mountingSince == nil)
        #expect(manager.runtime(for: drive.id).mountingElapsedSeconds == nil)
    }

    @Test func driveMatchingFolderRespectsPathBoundariesAndPrefersLongestMatch() {
        let work = CloudDrive(name: "Work", remoteName: "r1", provider: .googleDrive, mountPath: "/Volumes/Work")
        let work2 = CloudDrive(name: "Work 2", remoteName: "r2", provider: .googleDrive, mountPath: "/Volumes/Work 2")
        let nested = CloudDrive(name: "Work Sub", remoteName: "r3", provider: .googleDrive, mountPath: "/Volumes/Work/Sub")

        #expect(MountManager.driveMatchingFolder(URL(fileURLWithPath: "/Volumes/Work 2/sub"), in: [work]) == nil)
        #expect(MountManager.driveMatchingFolder(URL(fileURLWithPath: "/Volumes/Work 2/sub"), in: [work, work2])?.id == work2.id)
        #expect(MountManager.driveMatchingFolder(URL(fileURLWithPath: "/Volumes/Work/Sub/child"), in: [work, nested])?.id == nested.id)
        #expect(MountManager.driveMatchingFolder(URL(fileURLWithPath: "/Volumes/Work"), in: [work, work2])?.id == work.id)
        #expect(MountManager.driveMatchingFolder(URL(fileURLWithPath: "/Volumes/Other"), in: [work, work2]) == nil)
    }

    @MainActor
    @Test func handleFinderSyncRefreshDispatchesMatchedDriveAndReportsErrors() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 49233
        let prefix = "http://127.0.0.1:\(port)"
        let refreshHits = LockedArray<String>()
        let shouldFail = LockedArray<Bool>()
        RecordingURLProtocol.setHandler(forPrefix: prefix) { request, data in
            if request.url?.path == "/vfs/stats" {
                return (200, #"{"diskCache":{"bytesUsed":0},"inUse":1}"#)
            }
            if request.url?.path == "/core/quit" {
                return (200, "{}")
            }
            if !shouldFail.snapshot().isEmpty {
                return (500, "boom")
            }
            let decoded = (data.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }) ?? [:]
            let dir = decoded["dir"] ?? ""
            refreshHits.append(dir)
            return (200, #"{"result":{"\#(dir)":"OK"}}"#)
        }
        defer { RecordingURLProtocol.removeHandler(forPrefix: prefix) }

        let session = RecordingURLProtocol.session()
        let workPath = fx.root.appendingPathComponent("Work").path
        let drive = CloudDrive(name: "Work", remoteName: "omremote", provider: .googleDrive, mountPath: workPath)
        let (manager, rclone, store) = makeHarness(
            fx,
            rcPort: port,
            mountPath: workPath,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: session)
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive)
        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // Sibling prefix "/Work 2/sub" must NOT match "/Work" (covers guard-return branch).
        manager.handleFinderSyncRefresh(path: fx.root.appendingPathComponent("Work 2/sub").path)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(refreshHits.snapshot().isEmpty)

        // Matched folder dispatches refreshFolder and keeps lastError nil.
        let nested = fx.root.appendingPathComponent("Work/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        manager.handleFinderSyncRefresh(path: nested.path)
        let dispatched = await waitFor(30) { !refreshHits.snapshot().isEmpty }
        #expect(dispatched)
        #expect(manager.runtime(for: drive.id).lastError == nil)

        // RC failure flows into catch -> reportRefreshFailure while drive stays mounted.
        shouldFail.append(true)
        manager.handleFinderSyncRefresh(path: nested.path)
        let errored = await waitFor(30) { manager.runtime(for: drive.id).lastError != nil }
        #expect(errored)
        #expect(manager.phase(for: drive.id) == .mounted)

        await manager.unmount(drive)
    }

    // MARK: - Drive connectivity

    @MainActor
    @Test func connectivityStartsUnknownTracksNetworkChangesAndSeedsNewMounts() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive1 = makeDrive(fx, name: "Alpha")
        let drive2 = makeDrive(fx, name: "Beta")
        let (manager, rclone, store) = makeHarness(
            fx,
            rcloneMountPaths: [drive1.mountPath, drive2.mountPath]
        )
        store.settings.remountOnWake = false
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        store.upsert(drive1)
        store.upsert(drive2)

        #expect(manager.runtime(for: drive1.id).connectivity == .unknown)
        await manager.mount(drive1)
        #expect(manager.phase(for: drive1.id) == .mounted)
        #expect(manager.runtime(for: drive1.id).connectivity == .unknown)

        manager.handleNetworkChange(online: false)
        #expect(manager.runtime(for: drive1.id).connectivity == .offline)

        manager.handleNetworkChange(online: true)
        #expect(manager.runtime(for: drive1.id).connectivity == .online)

        manager.handleNetworkChange(online: false)
        await manager.mount(drive2)
        #expect(manager.phase(for: drive2.id) == .mounted)
        #expect(manager.runtime(for: drive1.id).connectivity == .offline)
        #expect(manager.runtime(for: drive2.id).connectivity == .offline)

        await manager.unmount(drive1)
        await manager.unmount(drive2)
    }
}
