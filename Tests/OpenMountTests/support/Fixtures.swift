import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Hermetic test fixtures: per-test temp directory trees and fake-binary
/// scripts. Everything lives under the system temp dir; tests never touch
/// the real /Volumes or system binaries (the injected SystemBinaries
/// table points here).
struct Fixtures {
    let root: URL

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var configStore: URL { root }

    /// Directory of fake executables for SystemBinaries injection. Each
    /// script is written under root/fake-bin/ with mode 755.
    @discardableResult
    func fakeBinaries(_ scripts: [String: String]) -> SystemBinaries {
        let bin = root.appendingPathComponent("fake-bin")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in scripts {
            let url = bin.appendingPathComponent(name)
            try? body.data(using: .utf8)?.write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return SystemBinaries(
            diskutil: bin.appendingPathComponent("diskutil").path,
            umount: bin.appendingPathComponent("umount").path,
            mount: bin.appendingPathComponent("mount").path,
            pgrep: bin.appendingPathComponent("pgrep").path,
            ps: bin.appendingPathComponent("ps").path,
            xattr: bin.appendingPathComponent("xattr").path,
            unzip: bin.appendingPathComponent("unzip").path,
            osascript: bin.appendingPathComponent("osascript").path,
            brewSearchPaths: [bin.appendingPathComponent("brew").path],
            rcloneSearchPaths: [bin.appendingPathComponent("rclone").path],
            environmentPath: "",
            fuseTSearchPaths: [bin.appendingPathComponent("fuse-t-present").path],
            macFUSEPaths: [bin.appendingPathComponent("macfuse-present").path]
        )
    }

    /// Fake rclone: logs each invocation (arguments, one line per run) and
    /// prints the given stdout lines, exiting with the given code. Used as
    /// RcloneService.updateBinary() input so service-level tests exercise
    /// REAL process spawning end to end.
    func fakeRclone(stdout: [String] = [], exitCode: Int32 = 0, slowSeconds: Double = 0) -> URL {
        let url = root.appendingPathComponent("fake-rclone")
        var body = """
        #!/bin/bash
        echo "$@" >> "\(root.path)/rclone-calls.log"

        """
        if slowSeconds > 0 {
            body += "sleep \(slowSeconds)\n"
        }
        for line in stdout {
            body += "echo '\(line)'\n"
        }
        body += "exit \(exitCode)\n"
        try? body.data(using: .utf8)?.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Recorded rclone invocation argument lines (one per run).
    func rcloneCalls() -> [String] {
        let log = root.appendingPathComponent("rclone-calls.log")
        guard let data = try? Data(contentsOf: log),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    /// Tears the fixture down: kills any process this fixture leaked, clears
    /// the uchg flags the fake rclone uses to emulate VFS locking, then
    /// deletes the tree. System binaries are called by absolute path so the
    /// SystemBinaries injection cannot redirect these cleanup calls.
    func cleanup() {
        terminateLeakedProcesses()
        self.runSystemCommand("/usr/bin/chflags", ["-R", "nouchg", root.path])
        try? FileManager.default.removeItem(at: root)
    }

    /// Kills processes whose command line references this fixture's root:
    /// the root embeds a unique UUID, so matches are exact per fixture.
    /// Stale-mount tests intentionally leave fake rclone daemons running;
    /// without this they reparent to launchd and accumulate across runs
    /// (376 leaked daemons once drove the host load average to 108).
    private func terminateLeakedProcesses() {
        // Fire-and-forget shell: TERM, a 0.3 s grace, then KILL for any
        // survivors. Runs entirely in a detached system process so the
        // main actor is never blocked (a Thread.sleep poll here once
        // stalled parallel suites for seconds per cleanup).
        let script = "pids=$(pgrep -f \"\(root.path)\"); [ -n \"$pids\" ] && kill -TERM $pids; sleep 0.3; pids=$(pgrep -f \"\(root.path)\"); [ -n \"$pids\" ] && kill -KILL $pids; exit 0"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// Runs a system binary, returning stdout (nil on failure). Cleanup is
    /// best effort and must never fail an otherwise-passing test.
    @discardableResult
    private func runSystemCommand(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }
}
