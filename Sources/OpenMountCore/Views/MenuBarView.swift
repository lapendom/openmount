// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI
import AppKit

/// Menu bar popover: drive list with one-click mount toggles, quick actions
/// (Open in Finder, Eject All, Settings, Quit), dependency and network
/// banners, and error surfacing with the rclone log.
struct MenuBarView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var mounts: MountManager
    @ObservedObject var dependencies: DependencyManager
    @ObservedObject var appUpdate: AppUpdateMonitor
    /// Passed through to DriveRow (Fix sign-in flow). Read-only here.
    let oauth: OAuthService
    @Environment(\.openWindow) private var openWindow
    /// Edit request handler (the popover's owner wires it to AppModel;
    /// tests inject a recorder).
    var onEditDrive: ((CloudDrive) -> Void)?
    /// New-connection request handler (the owner clears the AppModel's
    /// editing target so the wizard opens in create mode; tests inject a
    /// recorder).
    var onNewConnection: (() -> Void)?

    @MainActor
    init(
        store: ConfigStore,
        mounts: MountManager,
        dependencies: DependencyManager,
        oauth: OAuthService,
        appUpdate: AppUpdateMonitor? = nil,
        onEditDrive: ((CloudDrive) -> Void)? = nil,
        onNewConnection: (() -> Void)? = nil
    ) {
        self.store = store
        self.mounts = mounts
        self.dependencies = dependencies
        self.oauth = oauth
        self.appUpdate = appUpdate ?? AppUpdateMonitor()
        self.onEditDrive = onEditDrive
        self.onNewConnection = onNewConnection
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let version = appUpdate.installedUpdateVersion {
                updateBanner(version: version)
            }
            if case .failed(let message) = dependencies.rcloneState {
                banner(icon: "exclamationmark.triangle", text: UIStrings.rcloneProblem(message), tint: .red)
            } else if !dependencies.rcloneState.isOK {
                dependencyBanner
            }
            if !mounts.networkOnline {
                banner(icon: "wifi.slash", text: UIStrings.networkOfflineBanner, tint: .orange)
            }
            if dependencies.rcloneState.isOK {
                if store.drives.isEmpty {
                    emptyState
                } else {
                    driveList
                }
            }
            Divider()
            footer
        }
        .frame(width: 356)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text(Brand.appName)
                .font(.headline)
            Spacer()
            Button {
                onNewConnection?()
                openWindow(id: "add-connection")
            } label: {
                Image(systemName: "plus")
            }
            .help(UIStrings.addCloudDrive)
            Button {
                openWindow(id: "settings")
            } label: {
                Image(systemName: "gearshape")
            }
            .help(UIStrings.settings)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: Banners

    private func updateBanner(version: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(.accentColor)
            Text(version.isEmpty ? UIStrings.updateInstalledGeneric : UIStrings.updateInstalled(version))
                .font(.callout)
            Spacer()
            Button(UIStrings.restart) {
                appUpdate.restartToApplyUpdate()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }

    private var dependencyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(UIStrings.rcloneNotInstalled)
                .font(.callout)
            Spacer()
            Button(UIStrings.getStarted) {
                openWindow(id: "onboarding")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }

    private func banner(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundColor(tint)
            Text(text).font(.caption).foregroundColor(tint)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: Drive list

    private var driveList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(store.drives) { drive in
                    driveRowContent(for: drive)
                }
            }
        }
        .frame(maxHeight: 420)
    }

    /// One drive row plus its separator (all rows but the last). Internal
    /// so the probe harness can materialize the deferred ForEach content;
    /// RowDivider keeps the content tuple's type nameable from tests.
    @ViewBuilder
    func driveRowContent(for drive: CloudDrive) -> some View {
        DriveRow(
            drive: drive,
            runtime: mounts.runtime(for: drive.id),
            store: store,
            mounts: mounts,
            oauth: oauth,
            onEditDrive: onEditDrive
        )
        RowDivider(shown: drive.id != store.drives.last?.id)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.icloud")
                .font(.system(size: 34))
                .foregroundColor(.secondary)
                .padding(.top, 18)
            Text(UIStrings.noDrivesYet)
                .font(.callout.weight(.medium))
            Text(UIStrings.noDrivesHint)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button(UIStrings.addConnection) {
                onNewConnection?()
                openWindow(id: "add-connection")
            }
            .controlSize(.large)
            .padding(.bottom, 18)
        }
        .padding(.horizontal, 16)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 14) {
            Button(UIStrings.ejectAll) {
                Task { await mounts.ejectAll() }
            }
            .disabled(!store.drives.contains { mounts.phase(for: $0.id) == .mounted })
            Spacer()
            Text(UIStrings.mountedRatio(store.drives.filter { mounts.phase(for: $0.id) == .mounted }.count, store.drives.count))
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button(UIStrings.settings) {
                openWindow(id: "settings")
            }
            Button(UIStrings.quit) {
                NSApp.terminate(nil)
            }
        }
        .buttonStyle(.link)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Drive row

struct DriveRow: View {
    let drive: CloudDrive
    let runtime: DriveRuntime

    @ObservedObject var store: ConfigStore
    @ObservedObject var mounts: MountManager
    @ObservedObject var oauth: OAuthService
    @Environment(\.openWindow) private var openWindow
    /// Edit request handler (the popover's owner wires it to AppModel;
    /// tests inject a recorder).
    var onEditDrive: ((CloudDrive) -> Void)?
    private let pickRefreshFolder: (CloudDrive) -> URL?
    @State private var showLog = false
    @State private var showQueue = false
    @State private var confirmRemoval = false

    init(
        drive: CloudDrive,
        runtime: DriveRuntime,
        store: ConfigStore,
        mounts: MountManager,
        oauth: OAuthService,
        onEditDrive: ((CloudDrive) -> Void)? = nil,
        pickRefreshFolder: ((CloudDrive) -> URL?)? = nil
    ) {
        self.drive = drive
        self.runtime = runtime
        self.onEditDrive = onEditDrive
        self.store = store
        self.mounts = mounts
        self.oauth = oauth
        self.pickRefreshFolder = pickRefreshFolder ?? Self.runRefreshFolderPanel
    }

    var body: some View {
        HStack(spacing: 10) {
            ProviderIcon(provider: drive.provider)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(drive.name)
                        .font(.body.weight(.medium))
                    if drive.crypt != nil {
                        Image(systemName: "lock")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .help(UIStrings.encryptedWithCrypt)
                    }
                    if drive.readOnly {
                        Text(UIStrings.readOnly).font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 3)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.4)))
                    }
                }
                if drive.accountLabel != nil || drive.sanitizedRemotePath != nil {
                    // Account + subfolder on one metadata line: which
                    // account mounts this drive and which folder it
                    // exposes. Both optional; merged for density (the
                    // row's vertical height was the #2 complaint in
                    // issue #10's latest round).
                    HStack(spacing: 4) {
                        if let accountLabel = drive.accountLabel {
                            Text(accountLabel)
                                .foregroundColor(.secondary)
                        }
                        if drive.accountLabel != nil, drive.sanitizedRemotePath != nil {
                            Text("·").foregroundColor(.secondary) // ui-strings:allow - separator glyph, not copy
                        }
                        if let remotePath = drive.sanitizedRemotePath {
                            Text(remotePath)
                                .foregroundColor(.secondary)
                        }
                    }
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                if runtime.phase.isMountedLike, runtime.connectivity == .offline {
                    DriveStatusText(runtime: runtime)
                        .help(UIStrings.offlineDriveHelp)
                } else {
                    DriveStatusText(runtime: runtime)
                }
                if let cacheBytes = runtime.cacheBytes,
                   store.settings.showCacheUsage,
                   runtime.phase == .mounted {
                    Text(UIStrings.vfsCacheUsage(SizeFormatter.string(fromBytes: cacheBytes)))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture {
            if runtime.phase == .mounted {
                mounts.openInFinder(drive)
            }
        }
        .contextMenu {
            Button(UIStrings.editDrive) {
                onEditDrive?(drive)
                openWindow(id: "add-connection")
            }
            .help(UIStrings.editDriveHelp)
            Button(UIStrings.openInFinder) {
                mounts.openInFinder(drive)
            }
            .disabled(runtime.phase != .mounted)
            if drive.provider.authKind == .oauth, runtime.phase == .unmounted || runtime.phase.isFailure {
                Button(UIStrings.fixSignIn) {
                    Task { await mounts.reauthorize(drive, oauth: oauth) }
                }
                .help(UIStrings.fixSignInHelp)
            }
            if case .failed = runtime.phase {
                Button(UIStrings.showErrorLog) { showLog = true }
            }
            if runtime.phase == .mounted || runtime.phase == .unmounting {
                Button(UIStrings.showUploadQueue) {
                    mounts.refreshLogTail(for: drive.id)
                    showQueue = true
                }
                .help(UIStrings.showUploadQueueHelp)
            }
            if runtime.phase == .mounted {
                Button(UIStrings.refreshFolder) {
                    chooseFolderToRefresh()
                }
                Button(UIStrings.forceUnmount) {
                    Task { await mounts.unmount(drive, force: true) }
                }
            }
            if runtime.phase == .unmounting, runtime.uploadsPending != nil {
                Button(UIStrings.stopWaiting) {
                    mounts.skipUploadDrain(for: drive.id)
                }
                .help(UIStrings.stopWaitingHelp)
            }
            Divider()
            Button(UIStrings.removeDrive, role: .destructive) {
                confirmRemoval = true
            }
            .disabled(runtime.phase == .mounted || runtime.phase.isBusy)
        }
        .sheet(isPresented: $showLog, content: makeErrorLogSheet)
        .sheet(isPresented: $showQueue, content: makeQueueSheet)
        .alert(UIStrings.removeDriveTitle(drive.name), isPresented: $confirmRemoval) {
            Button(UIStrings.confirmRemoval, role: .destructive) {
                Task {
                    do {
                        try await mounts.deleteDrive(drive, force: true)
                    } catch {
                        // Surface the real reason (stale mount, busy
                        // mount) instead of silently keeping the drive.
                        await MainActor.run {
                            mounts.reportRemovalFailure(drive, error)
                        }
                    }
                }
            }
            Button(UIStrings.cancel, role: .cancel) {}
        } message: {
            let others = store.drivesSharingRemote(drive.remoteName, excluding: drive.id)
            if others.isEmpty {
                Text(UIStrings.removeFromCloudOnly)
            } else {
                Text(UIStrings.accountKeptExplanation(others.count))
            }
        }
    }

    func makeErrorLogSheet() -> LogSheet {
        // Live runtime, aligned with makeQueueSheet: the sheet tracks
        // the manager's state instead of the row's render-time snapshot
        // (defensive against the failure phase ever gaining a cadence).
        let live = mounts.runtime(for: drive.id)
        return LogSheet(drive: drive, runtime: live.phase == .unmounted ? runtime : live, mounts: mounts)
    }

    func makeQueueSheet() -> QueueSheet {
        let live = mounts.runtime(for: drive.id)
        return QueueSheet(
            drive: drive,
            runtime: live.phase == .unmounted ? runtime : live
        )
    }

    private func chooseFolderToRefresh() {
        guard mounts.canRefreshFolders(drive) else {
            mounts.reportRefreshFailure(
                drive,
                RcloneError.unexpectedMountState(MountManager.refreshFoldersHint)
            )
            return
        }
        guard let folder = pickRefreshFolder(drive) else { return }
        Task {
            do {
                try await mounts.refreshFolder(folder, on: drive)
                mounts.openFolderInFinder(folder)
            } catch {
                mounts.reportRefreshFailure(drive, error)
            }
        }
    }

    /// Isolated folder picker for folder refresh so tests can stub selection
    /// without running a live modal event loop.
    static func runRefreshFolderPanel(for drive: CloudDrive) -> URL? {
        let panel = refreshFolderPanel(for: drive)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func refreshFolderPanel(for drive: CloudDrive) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = UIStrings.refreshFolderPanelTitle(drive.name)
        panel.message = UIStrings.refreshFolderPanelMessage
        panel.prompt = UIStrings.refreshFolderPrompt
        panel.directoryURL = URL(fileURLWithPath: drive.mountPath, isDirectory: true)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        return panel
    }

    /// The row's mount toggle binding. Internal so the probe harness can
    /// exercise the set direction (SwiftUI only reads it during render;
    /// a switch flip calls set, which toggles the mount).
    var mountToggle: Binding<Bool> {
        Binding(
            get: { runtime.phase == .mounted },
            set: { _ in mounts.toggle(drive) }
        )
    }

    @ViewBuilder
    var control: some View {
        if runtime.phase.isBusy {
            ProgressView()
                .controlSize(.small)
        } else {
            Toggle("", isOn: mountToggle)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
    }
}

/// Horizontal separator between drive rows (all rows but the last).
/// Its own view type keeps the drive list's ForEach content tuple
/// nameable for the probe harness.
struct RowDivider: View {
    let shown: Bool

    var body: some View {
        if shown {
            Divider().padding(.horizontal, 12)
        }
    }
}
