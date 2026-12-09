// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation/// rclone --vfs-cache-mode preset exposed in the UI.
enum VFSMode: String, Codable, CaseIterable, Identifiable {
    case minimal
    case writes
    case full

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .minimal: return "Minimal"
        case .writes: return "Writes"
        case .full: return "Full"
        }
    }

    var explanation: String {
        switch self {
        case .minimal:
            return "Files stream straight from the cloud; only files being written are spooled. Lowest disk usage, but writes can be slow on NFS mounts."
        case .writes:
            return "All files opened for writing are cached and uploaded in the background. Reads still stream."
        case .full:
            return "Reads and writes are cached locally, so recently used files open instantly and large media streams smoothly. Recommended."
        }
    }
}
enum FilenameEncryption: String, Codable, CaseIterable, Identifiable {
    case off
    case standard
    case obfuscate

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Off (file names in clear)"
        case .standard: return "Standard (encrypt names)"
        case .obfuscate: return "Obfuscate (lightly obscured names)"
        }
    }
}

/// rclone crypt overlay settings. The overlay is a second rclone remote
/// (named <base>_crypt, type=crypt) wrapping the base remote. Encryption
/// passwords are stored ONLY in rclone.conf (obscured by rclone itself),
/// never in the JSON config.
struct CryptSettings: Codable, Equatable {
    var filenameEncryption: FilenameEncryption = .standard
    var directoryNameEncryption: Bool = true
    /// Whether a filename salt (crypt password2) is used.
    var usesFilenameSalt: Bool = false

    init() {}

    init(filenameEncryption: FilenameEncryption = .standard, directoryNameEncryption: Bool = true, usesFilenameSalt: Bool = false) {
        self.filenameEncryption = filenameEncryption
        self.directoryNameEncryption = directoryNameEncryption
        self.usesFilenameSalt = usesFilenameSalt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        filenameEncryption = try c.decodeIfPresent(FilenameEncryption.self, forKey: .filenameEncryption) ?? .standard
        directoryNameEncryption = try c.decodeIfPresent(Bool.self, forKey: .directoryNameEncryption) ?? true
        usesFilenameSalt = try c.decodeIfPresent(Bool.self, forKey: .usesFilenameSalt) ?? false
    }
}
