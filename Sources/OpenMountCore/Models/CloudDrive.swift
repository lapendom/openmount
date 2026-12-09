// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// A configured cloud drive: everything needed to mount and manage
/// one remote as a macOS volume.
struct CloudDrive: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// Volume name shown in Finder (and default /Volumes directory name).
    var name: String
    /// rclone config section name for the base remote. Several drives may
    /// share one section when they mount the same account.
    var remoteName: String
    var provider: ProviderKind
    /// Absolute mount point path, e.g. /Volumes/Google Drive.
    var mountPath: String
    var backend: MountBackend = .auto
    var readOnly: Bool = false
    /// Mount automatically at app launch (login item).
    var mountAtLogin: Bool = true
    var vfs: VFSSettings = VFSSettings()
    /// Non-nil => wrap the base remote in a rclone crypt overlay.
    var crypt: CryptSettings? = nil
    /// Additional raw rclone arguments (advanced). Whitespace separated.
    var extraArguments: String = ""
    /// Account identity shown in the UI (email or user-typed label for
    /// multi-account setups). Display metadata only - never a credential.
    var accountLabel: String? = nil
    /// Optional subfolder of the account to mount instead of its root
    /// (e.g. "Photos"): several drives on one account can each expose a
    /// different folder. nil mounts the root. With crypt enabled the
    /// path applies inside the crypt section's remote parameter, and
    /// the drive mounts the overlay as usual.
    var remotePath: String? = nil
    /// rclone config section name of the crypt overlay. Drives created
    /// since multi-account support store an explicitly allocated name so
    /// two encrypted drives can share one account remote; nil means the
    /// legacy derived name (remoteName + "_crypt"), matching v0.1.0
    /// configs byte for byte.
    var cryptSectionName: String? = nil

    init(name: String, remoteName: String, provider: ProviderKind, mountPath: String) {
        self.name = name
        self.remoteName = remoteName
        self.provider = provider
        self.mountPath = mountPath
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, remoteName, provider, mountPath, backend, readOnly, mountAtLogin, vfs, crypt, extraArguments
        case accountLabel, remotePath, cryptSectionName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        remoteName = try c.decode(String.self, forKey: .remoteName)
        provider = try c.decode(ProviderKind.self, forKey: .provider)
        mountPath = try c.decode(String.self, forKey: .mountPath)
        backend = try c.decodeIfPresent(MountBackend.self, forKey: .backend) ?? .auto
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        mountAtLogin = try c.decodeIfPresent(Bool.self, forKey: .mountAtLogin) ?? true
        vfs = try c.decodeIfPresent(VFSSettings.self, forKey: .vfs) ?? VFSSettings()
        crypt = try c.decodeIfPresent(CryptSettings.self, forKey: .crypt)
        extraArguments = try c.decodeIfPresent(String.self, forKey: .extraArguments) ?? ""
        accountLabel = try c.decodeIfPresent(String.self, forKey: .accountLabel)
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath)
        cryptSectionName = try c.decodeIfPresent(String.self, forKey: .cryptSectionName)
    }

    /// The rclone remote (with trailing colon) that should be mounted:
    /// the crypt overlay when enabled, otherwise the base remote with
    /// the subfolder path appended when set.
    var mountedRemote: String {
        if let crypt = cryptRemoteName {
            return crypt + ":"
        }
        return remoteName + ":" + (sanitizedRemotePath ?? "")
    }

    /// remotePath trimmed of whitespace and leading/trailing slashes;
    /// nil when empty. The crypt overlay carries the path instead.
    var sanitizedRemotePath: String? {
        guard let raw = remotePath else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? nil : trimmed
    }

    var cryptRemoteName: String? {
        guard crypt != nil else { return nil }
        return cryptSectionName ?? (remoteName + "_crypt")
    }
}
