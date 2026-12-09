// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import Darwin
import os

/// App-wide os.log handles. Tokens, passwords, and RC credentials are never
/// logged through these (or anywhere else).
enum Log {
    static let subsystem = Brand.logSubsystem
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

/// Line-level redaction predicate shared by every path that can surface
/// rclone output to the user (error rows, summaries, alerts): a line is
/// safe only when it is not token-, password-, or paste-block shaped.
enum LogRedaction {
    static func isSafe(line: String) -> Bool {
        let lower = line.lowercased()
        // Secret-SHAPED matches only: the bare word "password" appears
        // in rclone's legit error text (SSH auth failures list "attempted
        // methods [none password]"), which is exactly the cause a user
        // needs to see. Values-shaped keys (password=, "password":)
        // stay redacted.
        return !lower.contains("access_token")
            && !lower.contains("refresh_token")
            && !lower.contains("password=")
            && !lower.contains("password: ")
            && !lower.contains("\"password\"")
            && !line.hasPrefix("{")
            && !line.hasPrefix("--->")
            && !line.hasPrefix("<---")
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
    static func run(_ command: String, osascriptPath: String = "/usr/bin/osascript") async throws {
        let escaped = appleScriptLiteral(from: command)
        let script = "do shell script \(escaped) with administrator privileges"
        let outcome = try await Shell.run(osascriptPath, ["-e", script], timeout: 600)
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
