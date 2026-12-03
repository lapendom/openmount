import SwiftUI
import AppKit

/// Settings window: general behavior, binary management, VFS cache, about.
struct SettingsView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var dependencies: DependencyManager
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var loginItem: LoginItemManager
    @EnvironmentObject var rclone: RcloneService

    var body: some View {
        TabView {
            GeneralSettingsTab().tabItem { Label("General", systemImage: "gearshape") }
            BinariesSettingsTab().tabItem { Label("Engine", systemImage: "terminal") }
            CacheSettingsTab().tabItem { Label("Cache", systemImage: "internaldrive") }
            AboutSettingsTab().tabItem { Label("About", systemImage: "info.circle") }
        }
        .padding(16)
        .frame(width: 520, height: 480)
    }
}

// MARK: - General

struct GeneralSettingsTab: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var loginItem: LoginItemManager
    @EnvironmentObject var mounts: MountManager
    @ViewState private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Start OpenMount at login", isOn: $loginAtLogin)
                    .onChange(of: loginAtLogin) { enabled in
                        Task {
                            do {
                                try await loginItem.setEnabled(enabled)
                                loginError = nil
                            } catch {
                                loginAtLogin = !enabled
                                loginError = error.localizedDescription
                            }
                        }
                    }
                if !loginError.isEmptyOrNil {
                    Label(loginError ?? "", systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                        .font(.caption)
                }
                Text(loginItem.statusDescription)
                    .font(.caption)
                    .foregroundColor(.secondary)
            } header: {
                Text("Startup")
            }

            Section {
                Toggle("Re-mount drives after wake / network recovery", isOn: $store.settings.remountOnWake)
                Toggle("Unmount all drives when OpenMount quits", isOn: $store.settings.unmountAllOnQuit)
            } header: {
                Text("Behavior")
            } footer: {
                Text("By default mounts keep running when OpenMount quits (like external drives). At the next launch OpenMount adopts them again.")
            }

            Section {
                Toggle("Show VFS cache usage in the drive list", isOn: $store.settings.showCacheUsage)
            } header: {
                Text("Menu bar")
            }
        }
        .formStyle(.grouped)
        .onAppear { loginAtLogin = loginItem.enabled }
    }

    @ViewState private var loginAtLogin = false
}

private extension Optional {
    var isEmptyOrNil: Bool {
        switch self {
        case .none: return true
        case .some(let wrapped as String): return wrapped.isEmpty
        default: return false
        }
    }
}

// MARK: - Binaries

struct BinariesSettingsTab: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var dependencies: DependencyManager
    @EnvironmentObject var rclone: RcloneService

    @ViewState private var customPath: String = ""
    @ViewState private var working = false
    @ViewState private var message: String?
    @ViewState private var messageIsError = false

    var body: some View {
        Form {
            Section {
                switch dependencies.rcloneState {
                case .ok(let path, let version):
                    LabeledContent("Status") {
                        Label("rclone \(version.isEmpty ? "installed" : "v\(version)")", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                    LabeledContent("Path") { Text(path).font(.caption).textSelection(.enabled) }
                    if dependencies.isUsingManagedRclone {
                        Button("Check for rclone updates") { updateRclone() }
                            .disabled(working)
                    }
                case .missing, .failed:
                    LabeledContent("Status") {
                        Label("Not installed", systemImage: "circle.dashed")
                            .foregroundColor(.orange)
                    }
                    HStack {
                        Button("Install with Homebrew") { install(with: dependencies.installRcloneViaHomebrew) }
                            .disabled(!DependencyManager.isHomebrewInstalled)
                        Button("Download") { install(with: dependencies.installRcloneViaDownload) }
                    }
                    .disabled(working)
                case .installing(let step):
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(step)
                            .font(.caption).foregroundColor(.secondary)
                    }
                case .checking:
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking…")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Button("Re-detect") {
                    Task { await dependencies.refresh(preferredRclonePath: customPath) }
                }
                .disabled(working)
            } header: {
                Text("rclone")
            } footer: {
                Text("Search order: custom path below, ~/Library/Application Support/OpenMount/bin, /opt/homebrew/bin, /usr/local/bin, PATH.")
            }

            Section {
                HStack {
                    TextField("/path/to/rclone", text: $customPath)
                        .textFieldStyle(.roundedBorder)
                    Button("Browse…") { browseRclone() }
                }
                HStack {
                    Button("Use this path") {
                        let trimmed = customPath.trimmingCharacters(in: .whitespaces)
                        customPath = trimmed
                        store.settings.preferredRclonePath = trimmed.isEmpty ? nil : trimmed
                        Task { await dependencies.refresh(preferredRclonePath: trimmed) }
                    }
                    if store.settings.preferredRclonePath != nil {
                        Button("Clear") {
                            customPath = ""
                            store.settings.preferredRclonePath = nil
                            Task { await dependencies.refresh(preferredRclonePath: nil) }
                        }
                    }
                }
            } header: {
                Text("Custom rclone location")
            }

            Section {
                fuseRow(state: dependencies.fuseTState, name: "FUSE-T (kext-less)")
                fuseRow(state: dependencies.macFuseState, name: "macFUSE (kext)")
            } header: {
                Text("FUSE backends (optional)")
            } footer: {
                Text("The NFS engine works without either. FUSE-T install: \(DependencyManager.brewTapCommand)")
                    .textSelection(.enabled)
            }

            if let message {
                Label(message, systemImage: messageIsError ? "xmark.circle" : "checkmark.circle")
                    .foregroundColor(messageIsError ? .red : .green)
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .onAppear { customPath = store.settings.preferredRclonePath ?? "" }
    }

    private func fuseRow(state: DependencyManager.State, name: String) -> some View {
        LabeledContent(name) {
            switch state {
            case .ok:
                Label("Detected", systemImage: "checkmark.circle.fill").foregroundColor(.green)
            case .missing:
                Label("Not installed", systemImage: "circle.dashed").foregroundColor(.secondary)
            default:
                ProgressView().controlSize(.small)
            }
        }
    }

    private func browseRclone() {
        let panel = NSOpenPanel()
        panel.title = "Choose rclone Binary"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            customPath = url.path
            store.settings.preferredRclonePath = url.path
            Task { await dependencies.refresh(preferredRclonePath: url.path) }
        }
    }

    private func install(with operation: @escaping () async throws -> Void) {
        working = true
        message = nil
        messageIsError = false
        Task {
            do {
                try await operation()
                message = "rclone installed."
                messageIsError = false
            } catch {
                message = error.localizedDescription
                messageIsError = true
            }
            working = false
        }
    }

    private func updateRclone() {
        working = true
        message = nil
        messageIsError = false
        Task {
            do {
                try await dependencies.updateManagedRclone()
                message = "rclone updated."
                messageIsError = false
            } catch {
                message = error.localizedDescription
                messageIsError = true
            }
            working = false
        }
    }
}

// MARK: - Cache

struct CacheSettingsTab: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager

    @ViewState private var clearing = false
    @ViewState private var message: String?

    private var anyMounted: Bool {
        store.drives.contains { mounts.phase(for: $0.id) == .mounted }
    }

    var body: some View {
        Form {
            Section {
                ForEach(store.drives) { drive in
                    LabeledContent(drive.name) {
                        if mounts.phase(for: drive.id) == .mounted {
                            if let bytes = mounts.runtime(for: drive.id).cacheBytes {
                                Text(SizeFormatter.string(fromBytes: bytes))
                            } else {
                                Text("Measuring…").foregroundColor(.secondary)
                            }
                        } else {
                            Text("Not mounted").foregroundColor(.secondary)
                        }
                    }
                }
                if store.drives.isEmpty {
                    Text("No drives yet.").foregroundColor(.secondary)
                }
            } header: {
                Text("Per-drive VFS cache usage")
            }

            Section {
                Button("Open cache folder in Finder") {
                    try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(cacheDirectory)
                }
                Button("Clear all VFS caches", role: .destructive) {
                    Task { await clearCaches() }
                }
                .disabled(anyMounted || clearing)
                if anyMounted {
                    Text("Unmount all drives first - clearing the cache while mounted could discard pending uploads.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                if let message {
                    Text(message).font(.caption)
                }
            } header: {
                Text("Cache files")
            } footer: {
                Text("Each drive keeps its VFS cache in a private folder under \(cacheDirectory.path) (excluded from Time Machine). Caps per drive are set in each drive's options (default: 5 GB, 24 h).")
            }
        }
        .formStyle(.grouped)
    }

    private var cacheDirectory: URL {
        store.directory.appendingPathComponent("cache", isDirectory: true)
    }

    /// rclone's pre-0.2.0 default location; cleared once so nothing is
    /// orphaned after the per-drive cache relocation.
    private var legacyCacheDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/rclone", isDirectory: true)
    }

    private func clearCaches() async {
        clearing = true
        defer { clearing = false }
        let fm = FileManager.default
        var removed = true

        // Per-drive cache directories (vfs + vfsMeta live inside each).
        for drive in store.drives {
            let url = store.driveCacheDirectory(driveID: drive.id)
            do {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
            } catch {
                removed = false
                message = "Some cache files could not be removed: \(error.localizedDescription)"
            }
        }

        // One-time cleanup of the abandoned default location.
        for sub in ["vfs", "vfsMeta"] {
            let url = legacyCacheDirectory.appendingPathComponent(sub, isDirectory: true)
            do {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
            } catch {
                removed = false
                message = "Some legacy cache files could not be removed: \(error.localizedDescription)"
            }
        }
        if removed {
            message = "Cache cleared."
        }
    }
}

// MARK: - About

struct AboutSettingsTab: View {
    @EnvironmentObject var rclone: RcloneService

    /// Bundle version (CFBundleShortVersionString); falls back for
    /// bundle-less dev runs.
    private var appVersion: String {
        let short = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    AppIconView(size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("OpenMount")
                            .font(.headline)
                        Text("Version \(appVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                LabeledContent("License") { Text("MIT") }
                LabeledContent("Engine") {
                    Text(rclone.binaryVersion.map { "rclone v\($0) (MIT)" } ?? "rclone (MIT)")
                }
            }
            Section {
                LabeledContent("rclone") { Link("rclone.org", destination: URL(string: "https://rclone.org")!) }
                LabeledContent("FUSE-T") { Link("github.com/macos-fuse-t/fuse-t", destination: URL(string: "https://github.com/macos-fuse-t/fuse-t")!) }
            } header: {
                Text("Credits")
            } footer: {
                Text("FUSE-T is free for personal use; a commercial license applies when embedding it in a product. OpenMount only installs it as a system component and drives rclone's own FUSE integration.")
            }
        }
        .formStyle(.grouped)
    }
}
