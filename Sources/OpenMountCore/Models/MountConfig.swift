import Foundation

/// Which rclone mount engine to use for a drive.
///
/// - `nfs`: `rclone nfsmount` - kext-less, unprivileged, zero extra
///   dependencies (rclone runs an NFS server on a random loopback port and
///   mounts it with the built-in macOS NFS client). This is the engine
///   rclone itself recommends on modern macOS, and what `auto` resolves to.
/// - `fuse`: `rclone mount` - requires FUSE-T (kext-less) or macFUSE
///   (kext) to be installed. Appears as a local disk instead of a network
///   volume.
enum MountBackend: String, Codable, CaseIterable, Identifiable {
    case auto
    case nfs
    case fuse

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Automatic (NFS)"
        case .nfs: return "NFS (kext-less)"
        case .fuse: return "FUSE (FUSE-T / macFUSE)"
        }
    }

    var explanation: String {
        switch self {
        case .auto:
            return "NFS by default. Works on every Mac with no kernel extensions and no extra software."
        case .nfs:
            return "rclone nfsmount: kext-less, unprivileged, no dependencies. Appears as a network volume in Finder."
        case .fuse:
            return "rclone mount over FUSE-T or macFUSE. Appears as a local disk. Requires a FUSE implementation to be installed."
        }
    }

    /// Concrete engine for a mount operation.
    var resolved: ResolvedBackend {
        self == .fuse ? .fuse : .nfs
    }
}

enum ResolvedBackend: String, Codable {
    case nfs
    case fuse
}

/// rclone --vfs-cache-mode preset exposed in the UI.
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

/// Per-drive VFS / streaming settings mapped onto rclone mount flags.
///
/// The defaults (full mode, 5 GB cache cap, 24 h max age) keep the SSD safe
/// while streaming on demand; nothing is synced to disk wholesale.
struct VFSSettings: Codable, Equatable {
    var cacheMode: VFSMode = .full
    /// --vfs-cache-max-size in gigabytes. nil = no limit.
    var cacheMaxSizeGB: Int? = 5
    /// --vfs-cache-max-age in hours. nil = rclone default.
    var cacheMaxAgeHours: Int? = 24
    /// --dir-cache-time in minutes.
    var dirCacheTimeMinutes: Int = 30
    /// --vfs-read-chunk-size in megabytes: the smallest remote-read unit.
    /// 1 MB keeps Finder's thumbnail reads (64-512 KB) cheap - with the
    /// old 32 MB chunks every previewed image pulled 32 MB. Sequential
    /// streams still run fast: chunks double per read up to
    /// read-chunk-size-limit (64 MB).
    var readChunkSizeMB: Int = 1
    /// --vfs-read-ahead in megabytes (full cache mode only).
    /// nil = no read-ahead: 256M of prefetch saturates slow links and
    /// queues every interactive op behind bulk fetches (the Finder-stuck
    /// bug). Opt in for sequential media streaming.
    var readAheadMB: Int?
    /// --vfs-write-back in seconds.
    var writeBackSeconds: Int = 5
    /// --noapplexattr: skip com.apple.* extended attributes so Finder
    /// metadata chatter never round-trips to the cloud.
    /// (--noappledouble, which ignores .DS_Store and ._ AppleDouble files,
    /// is on by default in rclone.)
    var ignoreAppleXattr: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cacheMode = try c.decodeIfPresent(VFSMode.self, forKey: .cacheMode) ?? .full
        cacheMaxSizeGB = try c.decodeIfPresent(Int.self, forKey: .cacheMaxSizeGB) ?? 5
        cacheMaxAgeHours = try c.decodeIfPresent(Int.self, forKey: .cacheMaxAgeHours) ?? 24
        dirCacheTimeMinutes = try c.decodeIfPresent(Int.self, forKey: .dirCacheTimeMinutes) ?? 30
        readChunkSizeMB = try c.decodeIfPresent(Int.self, forKey: .readChunkSizeMB) ?? 1
        readAheadMB = try c.decodeIfPresent(Int.self, forKey: .readAheadMB)
        // Migration: configs saved under the OLD defaults carry them
        // explicitly (chunk 32 MB, read-ahead 256 MB - the value the
        // nil-default fix already calls the Finder-stuck bug). Remap the
        // old defaults to the smooth-browsing values so existing drives
        // get thumbnail-sized reads without a manual edit; custom values
        // survive untouched.
        if readChunkSizeMB == 32 {
            readChunkSizeMB = 1
        }
        if readAheadMB == 256 {
            readAheadMB = nil
        }
        writeBackSeconds = try c.decodeIfPresent(Int.self, forKey: .writeBackSeconds) ?? 5
        ignoreAppleXattr = try c.decodeIfPresent(Bool.self, forKey: .ignoreAppleXattr) ?? true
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

/// A configured cloud drive: everything OpenMount needs to mount it again.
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
