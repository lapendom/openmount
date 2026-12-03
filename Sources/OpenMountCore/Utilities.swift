import Foundation
import Darwin
import os

/// App-wide os.log handles. Tokens, passwords, and RC credentials are never
/// logged through these (or anywhere else).
enum Log {
    static let subsystem = "org.openmount.app"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let mount = Logger(subsystem: subsystem, category: "mount")
    static let shell = Logger(subsystem: subsystem, category: "shell")
    static let deps = Logger(subsystem: subsystem, category: "deps")
    static let config = Logger(subsystem: subsystem, category: "config")
}

enum System {
    /// CPU architecture using rclone download naming: "arm64" or "amd64".
    static var cpuArch: String {
        var uts = utsname()
        uname(&uts)
        let mirror = Mirror(reflecting: uts.machine)
        var machine = ""
        for child in mirror.children {
            guard let value = child.value as? Int8, value != 0 else { continue }
            machine.append(Character(UnicodeScalar(UInt8(value))))
        }
        return machine.hasPrefix("arm64") ? "arm64" : "amd64"
    }
}

/// Legal, Finder-friendly volume names: letters, digits, spaces, hyphen,
/// underscore and dot; no path separators; no leading/trailing dot; max 64.
enum VolumeNameSanitizer {
    static func sanitize(_ raw: String) -> String {
        var cleaned = ""
        var lastWasSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == " " {
                if !lastWasSpace && !cleaned.isEmpty {
                    cleaned.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            lastWasSpace = false
            if scalar == ":" || scalar == "/" || scalar == "\n" || scalar == "\t" { continue }
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "." {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        var name = cleaned.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        while name.hasSuffix(".") { name.removeLast() }
        name = String(name.prefix(64)).trimmingCharacters(in: .whitespaces)
        while name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? "Drive" : name
    }
}

/// rclone remote (config section) names: lowercase [a-z0-9_-] slug.
enum RemoteNameSanitizer {
    static func sanitize(_ raw: String) -> String {
        var slug = ""
        for scalar in raw.lowercased().unicodeScalars {
            if CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_").contains(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if scalar == " " || scalar == "." {
                slug.append("-")
            }
        }
        while slug.hasPrefix("-") { slug.removeFirst() }
        while slug.hasSuffix("-") { slug.removeLast() }
        slug = String(slug.prefix(48))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "drive" : slug
    }
}

/// Fixed-capacity thread-safe line buffer for mount logs.
final class RingBuffer: @unchecked Sendable {
    private var lines: [String] = []
    private let capacity: Int
    private let lock = NSLock()

    init(capacity: Int = 400) {
        self.capacity = max(1, capacity)
    }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        lines = []
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

enum SizeFormatter {
    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    static func string(fromBytes bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }
}

enum PrivilegedError: LocalizedError, Equatable {
    case cancelled
    case failed(exitCode: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Administrator authorization was cancelled."
        case .failed(let exitCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Privileged command failed (exit \(exitCode)): \(trimmed.isEmpty ? "unknown error" : trimmed)"
        }
    }
}

/// Runs shell commands as root through the native macOS administrator
/// password dialog (osascript). Used for exactly two operations:
/// creating mount point directories under /Volumes and installing the
/// FUSE-T pkg.
///
/// The command string is passed through as the AppleScript string body
/// ONLY: osascript executes it via `sh -c <command>`, so the command must
/// already contain proper per-argument shell quoting (use `shEscaped` on
/// each path/user argument). Wrapping the whole command in shEscaped would
/// make sh parse it as a single giant program name.
enum PrivilegedRunner {
    static func run(_ command: String) async throws {
        let escaped = appleScriptLiteral(from: command)
        let script = "do shell script \(escaped) with administrator privileges"
        let outcome = try await Shell.run("/usr/bin/osascript", ["-e", script], timeout: 600)
        if outcome.succeeded { return }
        let stderr = outcome.stderr
        if stderr.contains("User canceled") || stderr.contains("-128") {
            throw PrivilegedError.cancelled
        }
        throw PrivilegedError.failed(exitCode: outcome.exitCode, message: stderr)
    }

    /// Single-quote wrapping for sh, with the standard '\'' dance.
    static func shEscaped(_ command: String) -> String {
        "'" + command.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Double-quoted AppleScript string literal.
    static func appleScriptLiteral(from string: String) -> String {
        "\"" + string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Identifies a running app bundle by short version + build number so
/// double-clicking the same version opens the active popover instead of
/// launching a duplicate menu bar app.
struct AppVersionIdentity: Codable, Equatable {
    let shortVersion: String
    let buildVersion: String

    init?(infoDictionary: [String: Any]?) {
        guard let short = infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = infoDictionary?["CFBundleVersion"] as? String,
              !short.isEmpty, !build.isEmpty else {
            return nil
        }
        self.shortVersion = short
        self.buildVersion = build
    }

    init(shortVersion: String, buildVersion: String) {
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
    }
}

struct RunningInstanceRecord: Codable, Equatable {
    let pid: Int32
    let identity: AppVersionIdentity
}

@MainActor
enum SingleInstanceCoordinator {
    static let showPopoverNotification = Notification.Name("org.openmount.app.showPopover")

    static func notificationObject(bundleIdentifier: String, pid: Int32) -> String {
        "\(bundleIdentifier):\(pid)"
    }

    static func instanceFileURL(directory: URL? = nil) -> URL {
        (directory ?? ConfigStore.defaultDirectory()).appendingPathComponent("running-instance.json")
    }

    static func loadRecord(from url: URL) -> RunningInstanceRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RunningInstanceRecord.self, from: data)
    }

    static func saveRecord(_ record: RunningInstanceRecord, to url: URL) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func removeRecordIfOwned(pid: Int32, at url: URL) {
        guard loadRecord(from: url)?.pid == pid else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Returns true when a running instance shares `current` version and
    /// build number. Prefers the running process's recorded identity when
    /// `pid` matches, falling back to the bundle's Info.plist.
    static func matches(
        current: AppVersionIdentity,
        candidatePID: Int32,
        candidateBundleIdentity: AppVersionIdentity?,
        recorded: RunningInstanceRecord?
    ) -> Bool {
        if let recorded, recorded.pid == candidatePID {
            return recorded.identity == current
        }
        return candidateBundleIdentity == current
    }
}
