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

    /// Default: ~/Library/Application Support/OpenMount (created, mode 700).
    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("OpenMount", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? ConfigStore.defaultDirectory()
    }

    // MARK: - Load / persist

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(Persisted.self, from: data)
            drives = decoded.drives
            settings = decoded.settings
        } catch {
            Log.config.error("Failed to load config.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func persist() {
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

    func drive(withRemote remoteName: String) -> CloudDrive? {
        drives.first { $0.remoteName == remoteName }
    }

    // MARK: - Uniqueness

    /// Remote name unique among current drives (gdrive, gdrive-2, ...).
    func uniqueRemoteName(base: String) -> String {
        let slug = RemoteNameSanitizer.sanitize(base)
        var candidate = slug
        var counter = 2
        let taken = Set(drives.map(\.remoteName))
        while taken.contains(candidate) {
            candidate = "\(slug)-\(counter)"
            counter += 1
        }
        return candidate
    }

    /// Volume name unique among current drives.
    func uniqueVolumeName(base: String) -> String {
        let clean = VolumeNameSanitizer.sanitize(base)
        var candidate = clean
        var counter = 2
        let taken = Set(drives.map(\.name))
        while taken.contains(candidate) {
            candidate = "\(clean) \(counter)"
            counter += 1
        }
        return candidate
    }
}
