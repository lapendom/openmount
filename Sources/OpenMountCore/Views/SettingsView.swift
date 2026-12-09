// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI

/// Settings window: general behavior, binary management, VFS cache, about.
struct SettingsView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var dependencies: DependencyManager
    @ObservedObject var mounts: MountManager
    @ObservedObject var loginItem: LoginItemManager
    @ObservedObject var rclone: RcloneService

    init(
        store: ConfigStore,
        dependencies: DependencyManager,
        mounts: MountManager,
        loginItem: LoginItemManager,
        rclone: RcloneService
    ) {
        self.store = store
        self.dependencies = dependencies
        self.mounts = mounts
        self.loginItem = loginItem
        self.rclone = rclone
    }

    var body: some View {
        TabView {
            GeneralSettingsTab(store: store, loginItem: loginItem, mounts: mounts)
                .tabItem { Label("General", systemImage: "gearshape") }
            BinariesSettingsTab(store: store, dependencies: dependencies, rclone: rclone)
                .tabItem { Label("Engine", systemImage: "terminal") }
            CacheSettingsTab(store: store, mounts: mounts)
                .tabItem { Label("Cache", systemImage: "internaldrive") }
            AboutSettingsTab().tabItem { Label("About", systemImage: "info.circle") }
        }
        .padding(16)
        .frame(width: 520, height: 480)
    }
}

// MARK: - General

struct GeneralSettingsTab: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var loginItem: LoginItemManager
    @ObservedObject var mounts: MountManager
    @State private var loginError: String?

    /// The state parameters exist for the probe harness (see
    /// AddConnectionView): @State storage is copy-local for view values
    /// rendered outside a SwiftUI hierarchy. The defaults reproduce the
    /// previous initial values exactly.
    init(
        store: ConfigStore,
        loginItem: LoginItemManager,
        mounts: MountManager,
        loginAtLogin: Bool = false,
        loginError: String? = nil
    ) {
        self.store = store
        self.loginItem = loginItem
        self.mounts = mounts
        _loginAtLogin = State(initialValue: loginAtLogin)
        _loginError = State(initialValue: loginError)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Start \(Brand.appName) at login", isOn: $loginAtLogin)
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
                Toggle("Unmount all drives when \(Brand.appName) quits", isOn: $store.settings.unmountAllOnQuit)
            } header: {
                Text("Behavior")
            } footer: {
                Text("By default mounts keep running when \(Brand.appName) quits (like external drives). At the next launch \(Brand.appName) adopts them again.")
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

    @State private var loginAtLogin = false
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
    @ObservedObject var store: ConfigStore
    @ObservedObject var dependencies: DependencyManager
    @ObservedObject var rclone: RcloneService

    @State private var customPath: String = ""
    @State private var working = false
    @State private var message: String?

    /// Probe-harness state parameters (see AddConnectionView).
    init(
        store: ConfigStore,
        dependencies: DependencyManager,
        rclone: RcloneService,
        customPath: String = "",
        working: Bool = false,
        message: String? = nil
    ) {
        self.store = store
        self.dependencies = dependencies
        self.rclone = rclone
        _customPath = State(initialValue: customPath)
        _working = State(initialValue: working)
        _message = State(initialValue: message)
    }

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
                    if isManaged(path) {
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
                        Text("Checking ...")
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
                Text("Search order: custom path below, ~/Library/Application Support/\(Brand.supportDirectoryName)/bin, /opt/homebrew/bin, /usr/local/bin, PATH.")
            }

            Section {
                TextField("/path/to/rclone", text: $customPath)
                    .textFieldStyle(.roundedBorder)
                Button("Use this path") {
                    store.settings.preferredRclonePath = customPath.isEmpty ? nil : customPath
                    Task { await dependencies.refresh(preferredRclonePath: customPath) }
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
            }

            if let message {
                Label(message, systemImage: message.contains("fail") ? "xmark.circle" : "checkmark.circle")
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

    private var isManaged: (String) -> Bool {
        { path in path.hasPrefix(dependencies.managedBinDirectory.path) }
    }

    private func install(with operation: @escaping () async throws -> Void) {
        working = true
        message = nil
        Task {
            do {
                try await operation()
                message = "rclone installed."
            } catch {
                message = error.localizedDescription
            }
            working = false
        }
    }

    private func updateRclone() {
        working = true
        message = nil
        Task {
            do {
                try await dependencies.updateManagedRclone()
                message = "rclone updated."
            } catch {
                message = error.localizedDescription
            }
            working = false
        }
    }
}

// MARK: - Cache

struct CacheSettingsTab: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var mounts: MountManager

    @State private var clearing = false
    @State private var message: String?

    /// Test seam: roots the LEGACY VFS cache lookup at an injected
    /// directory so tests never touch the real ~/Library/Caches/rclone
    /// (SystemBinaries doctrine: fixed system locations are injectable).
    /// nil = the real user home, exactly like before.
    let legacyCacheRoot: URL?

    /// Probe-harness state parameters (see AddConnectionView).
    init(
        store: ConfigStore,
        mounts: MountManager,
        legacyCacheRoot: URL? = nil,
        clearing: Bool = false,
        message: String? = nil
    ) {
        self.store = store
        self.mounts = mounts
        self.legacyCacheRoot = legacyCacheRoot
        _clearing = State(initialValue: clearing)
        _message = State(initialValue: message)
    }

    private var anyMounted: Bool {
        store.drives.contains { mounts.phase(for: $0.id) == .mounted }
    }

    var body: some View {
        Form {
            Section {
                ForEach(store.drives) { drive in
                    LabeledContent(drive.name) {
                        if let bytes = mounts.runtime(for: drive.id).cacheBytes,
                           mounts.phase(for: drive.id) == .mounted {
                            Text(SizeFormatter.string(fromBytes: bytes))
                        } else {
                            Text("not mounted").foregroundColor(.secondary)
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
                Text("Each drive keeps its VFS cache in a private folder under \(cacheDirectory.path) (excluded from Time Machine). Caps per drive are set in each drive's options (default: \(Brand.defaultCacheMaxSizeGB) GB, \(Brand.defaultCacheMaxAgeHours) h).")
            }
        }
        .formStyle(.grouped)
    }

    private var cacheDirectory: URL {
        store.directory.appendingPathComponent("cache", isDirectory: true)
    }

    /// rclone's pre-0.2.0 default location; cleared once so nothing is
    /// orphaned after the per-drive cache relocation. The home root is
    /// injectable so tests point it at a temp tree.
    private var legacyCacheDirectory: URL {
        let home = legacyCacheRoot ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Caches/rclone", isDirectory: true)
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
    /// Bundle version (CFBundleShortVersionString); falls back for
    /// bundle-less dev runs.
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(Brand.appName) { Text(appVersion) }
                LabeledContent("License") { Text(Brand.license) }
                LabeledContent("Engine") { Text("rclone (MIT)") }
                LabeledContent("Project") { Link("View source", destination: URL(string: Brand.repositoryURL)!) }
                LabeledContent("Copyright") { Text(Brand.copyright) }
            } header: {
                Text("About")
            } footer: {
                Text(Brand.tagline)
            }
            Section {
                Text("\(Brand.appName) is open source and delegates all cloud protocols to rclone. Mounts use the rclone NFS engine by default: kext-less, unprivileged, and zero-dependency. FUSE-T or macFUSE can be used instead for local-disk semantics.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("How mounting works")
            }
            Section {
                LabeledContent("rclone") { Link("rclone.org", destination: URL(string: "https://rclone.org")!) }
                LabeledContent("FUSE-T") { Link("github.com/macos-fuse-t/fuse-t", destination: URL(string: "https://github.com/macos-fuse-t/fuse-t")!) }
            } header: {
                Text("Credits")
            } footer: {
                Text("FUSE-T is free for personal use; a commercial license applies when embedding it in a product. \(Brand.appName) only installs it as a system component and drives rclone's own FUSE integration.")
            }
        }
        .formStyle(.grouped)
    }
}
