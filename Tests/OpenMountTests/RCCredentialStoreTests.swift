// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// The persisted RC credential store: the mechanism that lets a
/// relaunched app control rclone processes it did not spawn (mounts
/// survive app quit). Round-trips, permissions, removal, and the two
/// reconciliation outcomes: full-feature adoption (RC reachable) and
/// the dark-remount reclaim (RC unreachable).
@Suite
@MainActor
struct RCCredentialStoreTests {

    // MARK: - Store persistence (fixture directory, never the real one)

    @Test func recordLoadRemoveRoundTrip() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let id = UUID()
        RCCredentialStore.record(driveID: id, user: "u1", password: "p1", in: fx.root)
        let loaded = RCCredentialStore.load(from: fx.root)
        #expect(loaded[id]?.user == "u1")
        #expect(loaded[id]?.password == "p1")

        // A second record rewrites the file (the atomic-write branch).
        let id2 = UUID()
        RCCredentialStore.record(driveID: id2, user: "u2", password: "p2", in: fx.root)
        #expect(RCCredentialStore.load(from: fx.root)[id]?.user == "u1")

        RCCredentialStore.remove(driveID: id, in: fx.root)
        RCCredentialStore.remove(driveID: id2, in: fx.root)
        #expect(RCCredentialStore.load(from: fx.root).isEmpty)
    }

    @Test func storeFileHasMode600() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let id = UUID()
        RCCredentialStore.record(driveID: id, user: "u", password: "p", in: fx.root)
        defer { RCCredentialStore.remove(driveID: id, in: fx.root) }

        let url = RCCredentialStore.fileURL(in: fx.root)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
    }

    @Test func corruptFileYieldsEmptyTable() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let url = RCCredentialStore.fileURL(in: fx.root)
        try Data("not json".utf8).write(to: url)
        #expect(RCCredentialStore.load(from: fx.root).isEmpty)
    }

    @Test func removeOnAnEmptyStoreIsANoOp() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Missing file: load yields [:], remove returns without writing.
        RCCredentialStore.remove(driveID: UUID(), in: fx.root)
        #expect(!FileManager.default.fileExists(atPath: RCCredentialStore.fileURL(in: fx.root).path))
    }

    // MARK: - Reconciliation: adoption vs. reclaim

    /// A log file carrying the RC notice + a live pid + stored credentials
    /// + a reachable RC (stubbed transport): exactly what a
    /// quit-and-relaunch leaves. reconcileAtLaunch must re-adopt the
    /// mount WITH control: port, credentials, and the stats poller.
    @Test func adoptionRestoresRCControlFromLogAndStore() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let port = 47921
        let stub = "http://127.0.0.1:\(port)"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":7},"inUse":1}"#),
            for: stub + "/vfs/stats"
        )
        defer { URLProtocolStub.removeResponse(for: stub + "/vfs/stats") }

        let (manager, rclone, store) = makeHarness(fx, port: port)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        let drive = makeDrive(fx)
        store.upsert(drive)

        await manager.mount(drive)
        #expect(manager.phase(for: drive.id) == .mounted)

        // The mount recorded the credentials; simulate the relaunch by
        // clearing the in-memory state and re-reconciling. The pgrep fake
        // reports the live pid (written to the pid file) so adoption
        // finds the process; the stubbed RC answers the health probe.
        let portBefore = manager.runtime(for: drive.id).rcPort
        let pidBefore = manager.runtime(for: drive.id).pid
        #expect(portBefore == port)
        #expect(pidBefore != nil)
        try String(pidBefore ?? 0).write(
            to: fx.root.appendingPathComponent("adopted-pid"), atomically: true, encoding: .utf8)

        manager.debugResetRuntimes()
        await manager.reconcileAtLaunch()

        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).rcPort == portBefore)
        #expect(manager.runtime(for: drive.id).pid == pidBefore)
        #expect(manager.runtime(for: drive.id).isExternal)
        // The adopted poller's first tick lands (control is real, not
        // just bookkeeping).
        let polled = await waitFor(10) { manager.runtime(for: drive.id).cacheBytes == 7 }
        #expect(polled)

        await manager.unmount(drive)
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] == nil)
    }

    /// Same relaunch, but the RC is unreachable (nothing listens on the
    /// announced port - credentials lost, log stale, or rclone wedged).
    /// The mount is a zombie: adopting it blind would leave it
    /// unmanageable. reconcileAtLaunch must reclaim it - unmount, then
    /// remount under fresh, recorded credentials.
    @Test func unreachableRCIsReclaimedByRemounting() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // No stubbed response on this port: the health probe gets
        // connection-refused and the mount is dark.
        let (manager, rclone, store) = makeHarness(fx, port: 4242)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        let drive = makeDrive(fx)
        store.upsert(drive)

        await manager.mount(drive)
        let pidBefore = manager.runtime(for: drive.id).pid
        #expect(pidBefore != nil)
        try String(pidBefore ?? 0).write(
            to: fx.root.appendingPathComponent("adopted-pid"), atomically: true, encoding: .utf8)

        manager.debugResetRuntimes()
        await manager.reconcileAtLaunch()

        // Reclaimed: mounted again as a fresh child with fresh
        // credentials (a NEW pid, not the orphan).
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid != pidBefore)
        #expect(manager.runtime(for: drive.id).rcPort == 4242)
        #expect(manager.runtime(for: drive.id).isExternal == false)
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] != nil)

        // The preserve contract: the reclaim detached the volume with
        // plain umount (which keeps the mount point directory) instead
        // of diskutil (which deletes it, forcing a privileged
        // re-creation prompt on the remount).
        let diskutilCalls = (try? String(
            contentsOf: fx.root.appendingPathComponent("diskutil-calls.log"), encoding: .utf8)) ?? ""
        #expect(!diskutilCalls.contains("unmount"))
        let umountCalls = (try? String(
            contentsOf: fx.root.appendingPathComponent("umount-calls.log"), encoding: .utf8)) ?? ""
        #expect(umountCalls.contains(drive.mountPath))

        await manager.unmount(drive)
        #expect(RCCredentialStore.load(from: fx.root)[drive.id] == nil)
    }

    /// A busy volume cannot be detached: the reclaim abandons the
    /// remount, the dark mount stays adopted (still serving files) with
    /// a visible warning, and the next launch retries. Never a silent
    /// wedge.
    @Test func busyDarkMountStaysAdoptedWithAWarningInsteadOfWedging() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, rclone, store) = makeHarness(fx, port: 4242, umountFails: true)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        let drive = makeDrive(fx)
        store.upsert(drive)

        await manager.mount(drive)
        let pidBefore = manager.runtime(for: drive.id).pid
        #expect(pidBefore != nil)
        try String(pidBefore ?? 0).write(
            to: fx.root.appendingPathComponent("adopted-pid"), atomically: true, encoding: .utf8)

        manager.debugResetRuntimes()
        await manager.reconcileAtLaunch()

        // Still mounted on the ORIGINAL process, with the failure
        // surfaced as a warning (the row shows it; nothing wedges).
        #expect(manager.phase(for: drive.id) == .mounted)
        #expect(manager.runtime(for: drive.id).pid == pidBefore)
        let message = manager.runtime(for: drive.id).lastError ?? ""
        #expect(message.contains("Could not unmount"))

        // Cleanup: unmount through the force ladder (diskutil force).
        await manager.unmount(drive, force: true)
        #expect(manager.phase(for: drive.id) == .unmounted)
    }

    // MARK: - Harness

    private func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return condition()
    }

    private func fakeRcloneScript(root: URL, mountPath: String, port: Int) -> String {
        let flag = "mounted-\(URL(fileURLWithPath: mountPath).lastPathComponent)"
        let lines = [
            "#!/bin/bash",
            #"echo "$@" >> "\#(root.path)/rclone-calls.log""#,
            #"case "$*" in"#,
            #"  *" serve nfs "*|*" nfsmount "*|*" mount "*)"#,
            #"    log="""#,
            #"    prev="""#,
            #"    for a in "$@"; do"#,
            #"      if [ "$prev" = "--log-file" ]; then log="$a"; fi"#,
            #"      prev="$a""#,
            #"    done"#,
            #"    rm -f "\#(root.path)/unmounted-flag""#,
            "    sleep 0.2",
            #"    echo "NOTICE : Serving remote control on http://127.0.0.1:\#(port)/" >> "$log""#,
            #"    echo "NOTICE : NFS Server running at 127.0.0.1:\#(port)/" >> "$log""#,
            #"    echo "$*" | grep -q " serve nfs " || touch "\#(root.path)/\#(flag)""#,
            "    _om_wait=0",
            #"    while [ $_om_wait -lt 3000 ]; do"#,
            #"      [ -f "\#(root.path)/unmounted-flag" ] && exit 0"#,
            #"      [ ! -d "\#(root.path)" ] && exit 0"#,
            "      sleep 0.1",
            #"      _om_wait=$((_om_wait + 1))"#,
            "    done",
            "    exit 0",
            "    ;;",
            "  *)",
            "    exit 0",
            "    ;;",
            #"esac"#,
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    private func mountTableScript(root: URL, mountPath: String) -> String {
        let flag = "mounted-\(URL(fileURLWithPath: mountPath).lastPathComponent)"
        let normalized = RcloneService.normalizeMountPath(mountPath)
        let lines = [
            "#!/bin/bash",
            #"if [ -f "\#(root.path)/\#(flag)" ]; then"#,
            #"  echo "omsrc: on \#(normalized) (nfsv4): ""#,
            "fi",
            "exit 0",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    private func diskutilScript(root: URL) -> String {
        let lines = [
            "#!/bin/bash",
            #"echo "diskutil $@" >> "\#(root.path)/diskutil-calls.log""#,
            #"rm -f "\#(root.path)"/mounted-*"#,
            #"touch "\#(root.path)/unmounted-flag""#,
            "exit 0",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// umount fake: the mountpoint-preserving detach the reclaim uses.
    /// Logs its call; flips the same flags the diskutil fake flips.
    private func umountScript(root: URL, fails: Bool) -> String {
        var lines = [
            "#!/bin/bash",
            #"echo "umount $@" >> "\#(root.path)/umount-calls.log""#,
        ]
        if fails {
            lines.append(#"echo "umount: realpath: Resource busy" >&2; exit 1"#)
        } else {
            lines.append(#"rm -f "\#(root.path)"/mounted-*"#)
            lines.append(#"touch "\#(root.path)"/unmounted-flag"#)
            lines.append("exit 0")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// pgrep fake: reports the pid recorded in the pid file (the test
    /// writes it after mount) with the full rclone signature.
    private func pgrepScript(root: URL, configPath: String, mountPath: String) -> String {
        let lines = [
            "#!/bin/bash",
            #"pid=$(cat "\#(root.path)/adopted-pid" 2>/dev/null)"#,
            #"if [ -n "$pid" ]; then"#,
            #"  echo "$pid \#(root.path)/fake-bin/rclone --config \#(configPath) nfsmount omremote: \#(mountPath) --volname Adopted""#,
            "fi",
            "exit 0",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    private func makeHarness(
        _ fx: Fixtures, port: Int, umountFails: Bool = false
    ) -> (manager: MountManager, rclone: RcloneService, store: ConfigStore) {
        let path = fx.root.appendingPathComponent("Adopted").path
        let scripts: [String: String] = [
            "rclone": fakeRcloneScript(root: fx.root, mountPath: path, port: port),
            "mount": mountTableScript(root: fx.root, mountPath: path),
            "diskutil": diskutilScript(root: fx.root),
            "umount": umountScript(root: fx.root, fails: umountFails),
            "mount_nfs": [
                "#!/bin/bash",
                #"echo "$@" >> "\#(fx.root.path)/mount-nfs-calls.log""#,
                #"touch "\#(fx.root.path)/mounted-$(basename "${@: -1}")""#,
                "exit 0",
            ].joined(separator: "\n") + "\n",
            "pgrep": pgrepScript(
                root: fx.root,
                configPath: fx.root.appendingPathComponent("rclone.conf").path,
                mountPath: path),
        ]
        let binaries = fx.fakeBinaries(scripts)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        let deps = DependencyManager(directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let store = ConfigStore(directory: fx.root)
        let manager = MountManager(
            store: store,
            rclone: rclone,
            dependencies: deps,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        return (manager, rclone, store)
    }

    private func makeDrive(_ fx: Fixtures, name: String = "Adopted") -> CloudDrive {
        CloudDrive(
            name: name, remoteName: "omremote", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent(name).path)
    }
}
