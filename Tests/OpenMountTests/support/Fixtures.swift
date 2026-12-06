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

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
