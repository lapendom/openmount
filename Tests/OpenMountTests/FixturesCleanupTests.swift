// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Regression: cleanup() must terminate processes the fixture leaked, not
/// just delete the directory tree. Before the fix, fake rclone mount
/// daemons survived test completion (reparented to launchd) and accumulated
/// across runs - 376 leaked daemons once drove the host load average to
/// 108 - and the uchg-locked VFS files blocked directory removal.
@Suite
struct FixturesCleanupTests {

    /// The canonical fake-daemon wait loop is self-limiting: when the
    /// fixture tree is deleted (crashed-run cleanup, or the fast-path
    /// remove without the leak-kill), the daemon notices the missing
    /// root and exits instead of spinning forever. This is the guard
    /// against orphaned fake-rclone pile-ups (78 and 65 accumulated in
    /// a single day; each spins at 10 Hz and inflates host load).
    private func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    @Test func fakeDaemonExitsWhenTheFixtureTreeDisappears() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let bin = fx.root.appendingPathComponent("fake-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let daemon = bin.appendingPathComponent("rclone")
        let script = """
        #!/bin/bash
        _om_wait=0
        while [ $_om_wait -lt 3000 ]; do
          [ -f "\(fx.root.path)/unmounted-flag" ] && exit 0
          [ ! -d "\(fx.root.path)" ] && exit 0
          sleep 0.1
          _om_wait=$((_om_wait + 1))
        done
        exit 0
        """
        try script.data(using: .utf8)!.write(to: daemon)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)

        let process = Process()
        process.executableURL = daemon
        process.arguments = ["nfsmount", "omremote:", fx.root.path]
        try process.run()
        #expect(process.isRunning)

        // The tree vanishes with no unmounted-flag (the crashed-run
        // case): the daemon must exit on its own within a poll or two.
        try FileManager.default.removeItem(at: fx.root)
        let exited = await waitFor(3) { !process.isRunning }
        #expect(exited)
    }

    @Test func cleanupTerminatesLeakedDaemonsAndRemovesLockedTree() async throws {
        var fx = Fixtures()
        fx.killsLeakedProcessesOnCleanup = true

        // A long-lived daemon whose command line references the fixture
        // root, exactly like a fake rclone a stale-mount test leaked.
        let bin = fx.root.appendingPathComponent("fake-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let daemon = bin.appendingPathComponent("rclone")
        try "#!/bin/bash\nwhile true; do sleep 1; done\n".data(using: .utf8)!.write(to: daemon)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)
        let process = Process()
        process.executableURL = daemon
        process.arguments = ["nfsmount", "omremote:", fx.root.path]
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        // A locked file the fake rclone leaves behind (VFS lock emulation).
        let cache = fx.root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let locked = cache.appendingPathComponent("locked")
        try "busy".data(using: .utf8)!.write(to: locked)
        _ = try await Shell.run(URL(fileURLWithPath: "/usr/bin/chflags"),
                                ["uchg", locked.path], timeout: 5)

        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(process.isRunning)

        fx.cleanup()

        // The cleanup shell is fire-and-forget (TERM, 0.3 s grace, KILL,
        // then rm): poll until BOTH the daemon is gone from the process
        // table and the tree (uchg flags and all) is removed.
        let deadline = Date().addingTimeInterval(5)
        var gone = false
        while Date() < deadline {
            let probe = try? await Shell.run(
                URL(fileURLWithPath: "/usr/bin/pgrep"), ["-f", fx.root.path], timeout: 5)
            let daemonGone = probe?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
            let treeGone = !FileManager.default.fileExists(atPath: fx.root.path)
            if daemonGone && treeGone {
                gone = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(gone)
    }
}
