import SwiftUI
import AppKit

/// Drive controls and application actions in the status item popover.
struct MenuBarView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var dependencies: DependencyManager
    @Environment(\.openWindow) private var openWindow
    @ViewState private var driveListHeight: CGFloat = 64

    private let driveListLimit: CGFloat = 400

    private var mountedCount: Int {
        store.drives.filter { mounts.phase(for: $0.id) == .mounted }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !mounts.networkOnline {
                notice("Network offline. Drives may be unresponsive.", icon: "wifi.slash")
            }
            switch dependencies.rcloneState {
            case .ok:
                if store.drives.isEmpty {
                    emptyState
                } else {
                    driveList
                }
            case .checking:
                dependencyProgress("Checking rclone…")
            case .installing(let step):
                dependencyProgress(step)
            case .missing:
                notice("rclone is not installed.", icon: "exclamationmark.triangle")
                Button("Get Started") { openWindow(id: "onboarding") }
                    .padding(.bottom, 16)
            case .failed(let message):
                notice("rclone: \(message)", icon: "exclamationmark.triangle")
            }
            Divider()
            footer
        }
        .frame(width: 384)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("OpenMount")
                    .font(.headline)
                if !store.drives.isEmpty {
                    Text("\(mountedCount) of \(store.drives.count) mounted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !store.drives.isEmpty {
                Button {
                    openWindow(id: "add-connection")
                } label: {
                    Label("Add Drive", systemImage: "plus")
                }
                .help("Add a cloud drive")
            }
            Button {
                openWindow(id: "settings")
            } label: {
                Label("Settings", systemImage: "gearshape").labelStyle(.iconOnly)
            }
            .help("Settings")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func notice(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
    }

    private func dependencyProgress(_ title: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(title).font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private var driveList: some View {
        ScrollView {
            driveRows.background {
                GeometryReader { geometry in
                    Color.clear.preference(key: DriveListHeight.self, value: geometry.size.height)
                }
            }
        }
        .frame(height: min(driveListHeight, driveListLimit))
        .scrollDisabled(driveListHeight <= driveListLimit)
        .onPreferenceChange(DriveListHeight.self) { height in
            if height > 0 { driveListHeight = height.rounded(.up) }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private var driveRows: some View {
        VStack(spacing: 0) {
            ForEach(store.drives) { drive in
                DriveRow(drive: drive, runtime: mounts.runtime(for: drive.id))
                if drive.id != store.drives.last?.id {
                    Divider().padding(.leading, 50)
                }
            }
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.icloud")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No drives connected")
                .font(.callout.weight(.medium))
            Button("Add a Drive") { openWindow(id: "add-connection") }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private var footer: some View {
        HStack {
            Button {
                Task { await mounts.ejectAll() }
            } label: {
                Label("Eject All", systemImage: "eject")
            }
            .help("Eject all mounted drives after pending uploads finish")
            .disabled(mountedCount == 0)
            Spacer()
            Button("Quit OpenMount") {
                NSApp.terminate(nil)
            }
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct DriveListHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Drive row

struct DriveRow: View {
    let drive: CloudDrive
    let runtime: DriveRuntime

    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var oauth: OAuthService
    private enum Tool: String, Identifiable {
        case log, options, queue, audit
        var id: String { rawValue }
    }

    @ViewState private var tool: Tool?
    @ViewState private var confirmForceEject = false
    @ViewState private var confirmRemoval = false

    private var details: [String] {
        var details = [drive.accountLabel, drive.sanitizedRemotePath.map { "Folder: \($0)" }].compactMap { $0 }
        if runtime.phase == .mounted, store.settings.showCacheUsage, let cacheBytes = runtime.cacheBytes {
            details.append("Cache: \(SizeFormatter.string(fromBytes: cacheBytes))")
        }
        return details
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ProviderIcon(provider: drive.provider, size: 32)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(drive.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .help(drive.name)
                    if drive.crypt != nil {
                        Image(systemName: "lock")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Encrypted")
                            .help("Encrypted with rclone crypt")
                    }
                    if drive.readOnly {
                        Text("Read-only")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Spacer(minLength: 8)
                    rowActions
                        .fixedSize()
                }
                DriveStatusText(runtime: runtime)
                if runtime.phase == .mounted, let status = runtime.uploadStatus, !status.isDrained {
                    queueButton(status)
                }
                if !details.isEmpty {
                    let detail = details.joined(separator: " · ")
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(detail)
                }
            }
        }
        .padding(10)
        .contentShape(Rectangle())
        .contextMenu { driveActions }
        .sheet(item: $tool) { selected in
            switch selected {
            case .log: LogSheet(drive: drive, runtime: runtime)
            case .options: DriveOptionsSheet(drive: drive)
            case .queue: UploadQueueSheet(drive: drive)
            case .audit: BatchAuditSheet(drive: drive)
            }
        }
        .alert("Force Unmount \(drive.name)?", isPresented: $confirmForceEject) {
            Button("Force Unmount", role: .destructive) {
                mounts.cancelEject(drive)
                Task { await mounts.unmount(drive, force: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Open file operations and in-progress uploads can be interrupted.")
        }
        .alert("Remove \(drive.name)?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    do {
                        try await mounts.deleteDrive(drive, force: true)
                    } catch {
                        showFolderError("Could Not Remove Drive", error.localizedDescription)
                    }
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

    private var rowActions: some View {
        HStack(spacing: 5) {
            control
            Menu {
                driveActions
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14))
                    .frame(width: 24, height: 24)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .accessibilityLabel("More actions for \(drive.name)")
            .help("More actions")
        }
        .controlSize(.small)
    }

    private func chooseFolderToRefresh() {
        guard mounts.canRefreshFolders(drive) else {
            showFolderError("Could Not Refresh Folder", "Eject and remount this drive in OpenMount to refresh folders.")
            return
        }
        if let folder = FolderPicker.choose(
            title: "Refresh a Folder on \(drive.name)",
            initial: drive.folderURL(relativePath: ""),
            prompt: "Refresh"
        ) {
            refreshAndOpen(folder)
        }
    }

    private func refreshAndOpen(_ folder: URL) {
        Task {
            do {
                try await mounts.refreshFolder(folder, on: drive)
                NSWorkspace.shared.open(folder)
            } catch {
                showFolderError("Could Not Refresh Folder", error.localizedDescription)
            }
        }
    }

    private func openFavorite(_ path: String) {
        guard let folder = drive.folderURL(relativePath: path) else {
            showFolderError("Could Not Open Folder", "This favorite has an invalid path.")
            return
        }
        refreshAndOpen(folder)
    }

    private func addFavorite() {
        guard let folder = FolderPicker.choose(title: "Add a Favorite Folder", initial: drive.folderURL(relativePath: "")) else { return }
        guard let path = MountManager.relativeFolderPath(folder, mountPath: drive.mountPath) else {
            showFolderError("Could Not Add Favorite", "Choose a folder inside \(drive.name).")
            return
        }
        do {
            try store.updateDrive(drive.id) {
                if !$0.favoriteFolders.contains(path) { $0.favoriteFolders.append(path) }
            }
        } catch {
            showFolderError("Could Not Add Favorite", error.localizedDescription)
        }
    }

    private func removeFavorite(_ path: String) {
        do {
            try store.updateDrive(drive.id) { $0.favoriteFolders.removeAll { $0 == path } }
        } catch {
            showFolderError("Could Not Remove Favorite", error.localizedDescription)
        }
    }

    private func showFolderError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func queueButton(_ status: UploadStatus) -> some View {
        let hasProblem = status.errors > 0 || status.outOfSpace
        let summary = [
            status.queued > 0 ? "\(status.queued) waiting" : nil,
            status.active > 0 ? "\(status.active) uploading" : nil,
            status.errors > 0 ? "\(status.errors) cache errors" : nil,
            status.outOfSpace ? "Cache disk full" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        return Button {
            tool = .queue
        } label: {
            Label {
                Text(summary).foregroundStyle(hasProblem ? Color.primary : Color.accentColor)
            } icon: {
                Image(systemName: hasProblem ? "exclamationmark.circle" : "arrow.up.circle")
                    .foregroundStyle(hasProblem ? Color.orange : Color.accentColor)
            }
            .font(.caption.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Upload Queue: \(summary)")
        .help("Open Upload Queue")
    }

    @ViewBuilder
    private var driveActions: some View {
        if runtime.phase == .mounted {
            Button("Open in Finder") { mounts.openInFinder(drive) }
            Button("Upload Queue…") { tool = .queue }
            if runtime.waitingToEject {
                Button("Cancel Scheduled Eject") { mounts.cancelEject(drive) }
            } else {
                Button("Eject After Uploads") { mounts.requestEject(drive) }
            }
            Divider()
            Button("Refresh Folder…") { chooseFolderToRefresh() }
            Menu("Favorite Folders") {
                ForEach(drive.favoriteFolders, id: \.self) { path in
                    Button(path.isEmpty ? "/" : path) { openFavorite(path) }
                }
                Button("Add Folder…") { addFavorite() }
                if !drive.favoriteFolders.isEmpty {
                    Menu("Remove Favorite") {
                        ForEach(drive.favoriteFolders, id: \.self) { path in
                            Button(path.isEmpty ? "/" : path) { removeFavorite(path) }
                        }
                    }
                }
            }
            Button("Compare Uploaded Files…") { tool = .audit }
            Divider()
        }
        Button("Edit Mount Options…") { tool = .options }
            .disabled(runtime.phase.isBusy)
        if drive.provider.authKind == .oauth, runtime.phase == .unmounted || runtime.phase.isFailure {
            Button("Fix Sign-in…") {
                Task { await mounts.reauthorize(drive, oauth: oauth) }
            }
        }
        if runtime.phase.isFailure {
            Button("Show Error Log") { tool = .log }
        }
        Divider()
        if runtime.phase == .mounted {
            Button("Force Unmount…", role: .destructive) { confirmForceEject = true }
                .disabled(runtime.batchUploadInProgress)
        } else {
            Button("Remove Drive…", role: .destructive) { confirmRemoval = true }
                .disabled(runtime.phase.isBusy)
        }
    }

    @ViewBuilder
    private var control: some View {
        switch runtime.phase {
        case .mounted:
            Button("Open") { mounts.openInFinder(drive) }
                .accessibilityLabel("Open \(drive.name) in Finder")
                .help("Open in Finder")
            if runtime.waitingToEject {
                Button("Cancel Eject") { mounts.cancelEject(drive) }
                    .accessibilityLabel("Cancel scheduled eject for \(drive.name)")
            } else {
                iconButton("Eject After Uploads", icon: "eject") { mounts.requestEject(drive) }
            }
        case .mounting, .unmounting:
            ProgressView()
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
        case .unmounted, .failed:
            let action = runtime.phase.isFailure ? "Retry Mounting" : "Mount"
            Button(runtime.phase.isFailure ? "Retry" : "Mount") { mounts.toggle(drive) }
                .accessibilityLabel("\(action): \(drive.name)")
        }
    }

    private func iconButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(title): \(drive.name)")
        .help(title)
    }
}
