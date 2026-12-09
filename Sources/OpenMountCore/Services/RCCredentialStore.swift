// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// Persists the per-mount RC credentials (drive id -> user/pass) so a
/// relaunched app can control rclone processes it did not spawn (the
/// mounts-survive-app-quit feature). The loopback RC is protected by
/// random basic-auth credentials; without this store they die with the
/// spawning process and adopted mounts run unmanageable (no stats, no
/// health check, no graceful quit - the "zombie mount" state).
///
/// The directory is injected by the caller (MountManager passes its
/// store's directory, the same isolation rule as the log files), so test
/// harnesses never touch the real user App Support folder.
///
/// File: <directory>/rc-credentials.json, mode 600 (same trust level as
/// rclone.conf: readable only by the user).
enum RCCredentialStore {
    static let fileName = "rc-credentials.json"

    struct Entry: Codable, Equatable {
        let user: String
        let password: String
    }

    static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// Reads the store; missing/corrupt file yields an empty table.
    static func load(from directory: URL) -> [UUID: Entry] {
        guard let data = try? Data(contentsOf: fileURL(in: directory)),
              let table = try? JSONDecoder().decode([UUID: Entry].self, from: data) else {
            return [:]
        }
        return table
    }

    /// Writes the full table (mode 600).
    static func save(_ table: [UUID: Entry], to directory: URL) {
        guard let data = try? JSONEncoder().encode(table) else { return }
        let fm = FileManager.default
        let url = fileURL(in: directory)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
        } else {
            try? data.write(to: url, options: [.atomic])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Records one mount's credentials.
    static func record(driveID: UUID, user: String, password: String, in directory: URL) {
        var table = load(from: directory)
        table[driveID] = Entry(user: user, password: password)
        save(table, to: directory)
    }

    /// Drops one mount's credentials (unmount/removal).
    static func remove(driveID: UUID, in directory: URL) {
        var table = load(from: directory)
        guard table[driveID] != nil else { return }
        table[driveID] = nil
        save(table, to: directory)
    }
}
