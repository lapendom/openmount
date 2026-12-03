import SwiftUI
import AppKit

/// Menu bar popover: drive list with one-click mount toggles, quick actions
/// (Open in Finder, Eject All, Settings, Quit), dependency and network
/// banners, and error surfacing with the rclone log.
struct MenuBarView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var dependencies: DependencyManager
    @EnvironmentObject var loginItem: LoginItemManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if case .failed(let message) = dependencies.rcloneState {
                banner(icon: "exclamationmark.triangle", text: "rclone problem: \(message)", tint: .red)
            } else if !dependencies.rcloneState.isOK {
                dependencyBanner
            }
            if !mounts.networkOnline {
                banner(icon: "wifi.slash", text: "Network offline - drives may be unresponsive", tint: .orange)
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
            Text("OpenMount")
                .font(.headline)
            Spacer()
            Button {
                openWindow(id: "add-connection")
            } label: {
                Image(systemName: "plus")
            }
            .help("Add a cloud drive")
            Button {
                openWindow(id: "settings")
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: Banners

    private var dependencyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text("rclone is not installed")
                .font(.callout)
            Spacer()
            Button("Get Started") {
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
                    DriveRow(drive: drive, runtime: mounts.runtime(for: drive.id))
                    if drive.id != store.drives.last?.id {
                        Divider().padding(.horizontal, 12)
                    }
                }
            }
        }
        .frame(maxHeight: 420)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.icloud")
                .font(.system(size: 34))
                .foregroundColor(.secondary)
                .padding(.top, 18)
            Text("No cloud drives yet")
                .font(.callout.weight(.medium))
            Text("Mount Google Drive, OneDrive, Dropbox, S3 or SFTP as a volume on your Mac.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("Add Connection") {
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
            Button("Eject All") {
                Task { await mounts.ejectAll() }
            }
            .disabled(!store.drives.contains { mounts.phase(for: $0.id) == .mounted })
            Spacer()
            Text("\(store.drives.filter { mounts.phase(for: $0.id) == .mounted }.count)/\(store.drives.count) mounted")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button("Settings") {
                openWindow(id: "settings")
            }
            Button("Quit") {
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

    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var oauth: OAuthService
    @ViewState private var showLog = false
    @ViewState private var confirmRemoval = false

    var body: some View {
        HStack(spacing: 10) {
            ProviderIcon(provider: drive.provider)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(drive.name)
                        .font(.body.weight(.medium))
                    if drive.crypt != nil {
                        Image(systemName: "lock")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .help("Encrypted with rclone crypt")
                    }
                    if drive.readOnly {
                        Text("RO").font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 3)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.4)))
                    }
                }
                if let accountLabel = drive.accountLabel {
                    // Which account this drive mounts (multi-account
                    // setups): email or user-typed label, never a secret.
                    Text(accountLabel)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let remotePath = drive.sanitizedRemotePath {
                    // The subfolder this drive exposes, when not the root.
                    Text(remotePath)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                DriveStatusText(runtime: runtime)
                if let cacheBytes = runtime.cacheBytes,
                   store.settings.showCacheUsage,
                   runtime.phase == .mounted {
                    Text("VFS cache \(SizeFormatter.string(fromBytes: cacheBytes))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            if runtime.phase == .mounted {
                mounts.openInFinder(drive)
            }
        }
        .contextMenu {
            Button("Open in Finder") {
                mounts.openInFinder(drive)
            }
            .disabled(runtime.phase != .mounted)
            if drive.provider.authKind == .oauth, runtime.phase == .unmounted || runtime.phase.isFailure {
                Button("Fix sign-in...") {
                    Task { await mounts.reauthorize(drive, oauth: oauth) }
                }
                .help("Opens the provider's sign-in page again and stores the fresh token for this account, then remounts")
            }
            if case .failed = runtime.phase {
                Button("Show Error Log") { showLog = true }
            }
            if runtime.phase == .mounted {
                Button("Refresh Folder…") {
                    chooseFolderToRefresh()
                }
                Button("Force Unmount") {
                    Task { await mounts.unmount(drive, force: true) }
                }
            }
            Divider()
            Button("Remove Drive...", role: .destructive) {
                confirmRemoval = true
            }
            .disabled(runtime.phase == .mounted || runtime.phase.isBusy)
        }
        .sheet(isPresented: $showLog) {
            LogSheet(drive: drive, runtime: runtime)
        }
        .alert("Remove \(drive.name)?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    try? await mounts.deleteDrive(drive, force: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let others = store.drivesSharingRemote(drive.remoteName, excluding: drive.id)
            if others.isEmpty {
                Text("This deletes the connection settings (rclone remote). Files already uploaded to the cloud are untouched.")
            } else {
                Text("Only this drive is removed; the account's sign-in is kept because \(others.count) other drive\(others.count == 1 ? "" : "s") still use\(others.count == 1 ? "s" : "") it. Files already uploaded to the cloud are untouched.")
            }
        }
    }

    private func chooseFolderToRefresh() {
        guard mounts.canRefreshFolders(drive) else {
            showRefreshError("Eject and remount this drive in OpenMount to refresh folders.")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Refresh a Folder on \(drive.name)"
        panel.message = "Choose a folder to reload its listing from the server."
        panel.prompt = "Refresh"
        panel.directoryURL = URL(fileURLWithPath: drive.mountPath, isDirectory: true)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        Task {
            do {
                try await mounts.refreshFolder(folder, on: drive)
                NSWorkspace.shared.open(folder)
            } catch {
                showRefreshError(error.localizedDescription)
            }
        }
    }

    private func showRefreshError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could Not Refresh Folder"
        alert.informativeText = message
        alert.runModal()
    }

    @ViewBuilder
    private var control: some View {
        if runtime.phase.isBusy {
            ProgressView()
                .controlSize(.small)
        } else {
            Toggle("", isOn: Binding(
                get: { runtime.phase == .mounted },
                set: { _ in mounts.toggle(drive) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
    }
}
