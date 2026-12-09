// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// App-level (non-drive) settings persisted next to the drive list.
struct AppSettings: Codable, Equatable {
    /// Register the app as a login item (SMAppService).
    var launchAtLogin: Bool = false
    /// Unmount every drive when the app quits (default: keep mounts alive).
    var unmountAllOnQuit: Bool = false
    /// After wake / network recovery, remount login drives that died.
    var remountOnWake: Bool = true
    /// Show VFS cache usage per drive in the menu bar list.
    var showCacheUsage: Bool = true
    /// Preferred rclone binary path (user override).
    var preferredRclonePath: String?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        unmountAllOnQuit = try c.decodeIfPresent(Bool.self, forKey: .unmountAllOnQuit) ?? false
        remountOnWake = try c.decodeIfPresent(Bool.self, forKey: .remountOnWake) ?? true
        showCacheUsage = try c.decodeIfPresent(Bool.self, forKey: .showCacheUsage) ?? true
        preferredRclonePath = try c.decodeIfPresent(String.self, forKey: .preferredRclonePath)
    }
}

/// One already-configured account (rclone config section) a new drive can
/// reuse without a second sign-in. Grouped from the saved drives of one
/// provider: one remote section per account, possibly referenced by
/// several drives.
struct ExistingAccount: Identifiable, Equatable {
    let remoteName: String
    let label: String?
    let driveCount: Int
    /// Name of the first drive using this account: the display fallback
    /// when no label is known (legacy v0.1.0 accounts), so two label-less
    /// accounts of one provider stay distinguishable in the picker.
    let firstDriveName: String?

    var id: String { remoteName }
    var title: String { label ?? firstDriveName ?? remoteName }
}

/// Mount-point identity: APFS default volumes are case-insensitive and
/// symlinked paths (/var -> /private/var) denote the same directory, so
/// path comparisons and uniqueness checks must fold both. Pure and
/// unit-tested; the resolution mirrors RcloneService.normalizeMountPath
/// but is safe for non-existent paths (parent resolution).
enum MountPathKey {
    /// Case-folded, realpath-resolved, whitespace-trimmed path.
    static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        let resolved = RcloneService.normalizeMountPath(trimmed)
        return resolved.precomposedStringWithCanonicalMapping.lowercased()
    }
}

/// Application Support persistence: the drive list plus app settings as one
/// JSON file (atomic writes, mode 600). rclone secrets live separately in
/// rclone.conf - this file never contains credentials.
@MainActor
final class ConfigStore: ObservableObject {
    @Published private(set) var drives: [CloudDrive] = []
    @Published var settings = AppSettings() {
        didSet { persist() }
    }

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent("config.json") }

    /// Default: ~/Library/Application Support/<Brand.supportDirectoryName> (created, mode 700).
    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(Brand.supportDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? ConfigStore.defaultDirectory()
    }

    // MARK: - Load / persist

    /// True when the last load failed (corrupt file). Persist is
    /// blocked until the failure is acknowledged so a corrupt file
    /// is never silently overwritten with an empty drive list.
    private(set) var loadFailed = false

    func load() {
        loadFailed = false
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(Persisted.self, from: data)
            if decoded.version > Persisted.currentVersion {
                // Config written by a newer OpenMount: warn - unknown
                // fields are ignored on load and would be dropped by
                // the next save. Downgrade before saving again if the
                // newer data matters.
                Log.config.error("config.json was written by a newer \(Brand.appName) (version \(decoded.version)); unknown fields are ignored and would be dropped on save.")
            }
            drives = decoded.drives
            settings = decoded.settings
        } catch {
            loadFailed = true
            // Move the corrupt file aside so the next persist doesn't
            // silently destroy the user's drive list.
            let backup = fileURL.appendingPathExtension("corrupt")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            Log.config.error("config.json was corrupt (\(error.localizedDescription, privacy: .public)); moved to \(backup.lastPathComponent, privacy: .public). The drive list was NOT loaded.")
        }
    }

    /// Acknowledges a load failure and unblocks persist.
    func acknowledgeLoadFailure() {
        loadFailed = false
    }

    private func persist() {
        // Never overwrite a file that failed to load: the in-memory
        // state is incomplete and saving would destroy the user's data.
        guard !loadFailed else { return }
        let payload = Persisted(drives: drives, settings: settings)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.config.error("Failed to save config.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private struct Persisted: Codable {
        static let currentVersion = 1
        var version: Int = 1
        var drives: [CloudDrive]
        var settings: AppSettings
    }

    // MARK: - Drive list mutations

    func upsert(_ drive: CloudDrive) {
        if let index = drives.firstIndex(where: { $0.id == drive.id }) {
            drives[index] = drive
        } else {
            drives.append(drive)
        }
        persist()
    }

    func remove(driveID: UUID) {
        drives.removeAll { $0.id == driveID }
        persist()
    }

    func drive(id: UUID) -> CloudDrive? {
        drives.first { $0.id == id }
    }

    // MARK: - Cache directories

    /// Per-drive VFS cache directory under the store's Application
    /// Support root. The single source of truth shared by the mount
    /// spawn, drive deletion, and the Settings cache tab.
    static func driveCacheDirectory(root: URL, driveID: UUID) -> URL {
        root.appendingPathComponent("cache/\(driveID.uuidString)", isDirectory: true)
    }

    func driveCacheDirectory(driveID: UUID) -> URL {
        Self.driveCacheDirectory(root: directory, driveID: driveID)
    }

    // MARK: - Uniqueness

    /// Remote name unique among current drives (gdrive, gdrive-2, ...).
    /// The taken set includes crypt overlay section names as well, so a
    /// new base remote can never collide with an existing overlay
    /// ("backup" vs "backup_crypt").
    func uniqueRemoteName(base: String) -> String {
        let slug = RemoteNameSanitizer.sanitize(base)
        var candidate = slug
        var counter = 2
        let taken = takenRemoteNames()
        while taken.contains(candidate) {
            candidate = "\(slug)-\(counter)"
            counter += 1
        }
        return candidate
    }

    /// Volume name unique among current drives. Case-insensitive: the
    /// default APFS volume treats "backup" and "Backup" as the same
    /// directory, so the taken set folds case.
    func uniqueVolumeName(base: String) -> String {
        let clean = VolumeNameSanitizer.sanitize(base)
        var candidate = clean
        var counter = 2
        let taken = Set(drives.map { MountPathKey.normalize($0.name) })
        while taken.contains(MountPathKey.normalize(candidate)) {
            candidate = "\(clean) \(counter)"
            counter += 1
        }
        return candidate
    }

    // MARK: - Accounts (remotes shared by several drives)

    /// Other drives that mount the same account remote. Empty means the
    /// asking drive is the remote's last user and it may be deleted from
    /// rclone.conf when that drive is removed.
    func drivesSharingRemote(_ remoteName: String, excluding driveID: UUID) -> [CloudDrive] {
        drives.filter { $0.remoteName == remoteName && $0.id != driveID }
    }

    /// The drive already mounting at the given path (case-insensitive,
    /// symlink-resolved), if any. The asking drive never conflicts with
    /// itself. This is the guard behind duplicate mount paths - a
    /// collision would make the second drive permanently unmountable.
    func conflictingDrive(mountPath: String, excluding driveID: UUID) -> CloudDrive? {
        let key = MountPathKey.normalize(mountPath)
        return drives.first {
            $0.id != driveID && MountPathKey.normalize($0.mountPath) == key
        }
    }

    /// Accounts already configured for a provider, in first-use order,
    /// grouped by remote section. The label is the group's first
    /// non-empty account label; label-less groups fall back to the
    /// first drive's name so they stay distinguishable.
    func existingAccounts(for provider: ProviderKind) -> [ExistingAccount] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var labels: [String: String] = [:]
        var firstDriveNames: [String: String] = [:]
        for drive in drives where drive.provider == provider {
            if counts[drive.remoteName] == nil {
                order.append(drive.remoteName)
                firstDriveNames[drive.remoteName] = drive.name
            }
            counts[drive.remoteName, default: 0] += 1
            if labels[drive.remoteName] == nil,
               let label = drive.accountLabel?.trimmingCharacters(in: .whitespaces),
               !label.isEmpty {
                labels[drive.remoteName] = label
            }
        }
        return order.map { remote in
            ExistingAccount(
                remoteName: remote,
                label: labels[remote],
                driveCount: counts[remote] ?? 0,
                firstDriveName: firstDriveNames[remote]
            )
        }
    }

    /// All rclone section names currently in use: every drive's base
    /// remote plus every drive's crypt overlay.
    private func takenRemoteNames() -> Set<String> {
        var taken = Set(drives.map(\.remoteName))
        for drive in drives {
            if let overlay = drive.cryptRemoteName {
                taken.insert(overlay)
            }
        }
        return taken
    }

    /// Crypt overlay section name for a new encrypted drive on the given
    /// base remote: the legacy derived name when free, then -2, -3, ...
    /// Storing an allocated name keeps two encrypted drives on one shared
    /// account remote from overwriting each other's overlay.
    func uniqueCryptRemoteName(remoteName: String) -> String {
        let base = remoteName + "_crypt"
        var candidate = base
        var counter = 2
        let taken = takenRemoteNames()
        while taken.contains(candidate) {
            candidate = "\(base)-\(counter)"
            counter += 1
        }
        return candidate
    }
}
