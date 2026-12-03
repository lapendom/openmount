import SwiftUI
import AppKit

@MainActor
enum FolderPicker {
    static func choose(title: String, initial: URL? = nil, prompt: String = "Choose") -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.directoryURL = initial
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct DriveOptionsSheet: View {
    let drive: CloudDrive
    @EnvironmentObject private var mounts: MountManager
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draft: CloudDrive
    @ViewState private var applying = false
    @ViewState private var error: String?

    init(drive: CloudDrive) {
        self.drive = drive
        _draft = ViewState(wrappedValue: drive)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit \(drive.name)").font(.headline)
            Form {
                Picker("Mount engine", selection: $draft.backend) {
                    ForEach(MountBackend.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("Streaming preset", selection: $draft.vfs.cacheMode) {
                    ForEach(VFSMode.allCases) { Text($0.displayName).tag($0) }
                }
                Stepper("Directory cache: \(draft.vfs.dirCacheTimeMinutes) min", value: $draft.vfs.dirCacheTimeMinutes, in: 1...1440)
                Stepper("Write-back delay: \(draft.vfs.writeBackSeconds) s", value: $draft.vfs.writeBackSeconds, in: 0...600)
                Stepper("Cache cap: \(draft.vfs.cacheMaxSizeGB ?? 5) GB", value: Binding(
                    get: { draft.vfs.cacheMaxSizeGB ?? 5 },
                    set: { draft.vfs.cacheMaxSizeGB = $0 }
                ), in: 1...500)
                Stepper("Cache age: \(draft.vfs.cacheMaxAgeHours ?? 24) h", value: Binding(
                    get: { draft.vfs.cacheMaxAgeHours ?? 24 },
                    set: { draft.vfs.cacheMaxAgeHours = $0 }
                ), in: 1...720)
                Toggle("Read-only mount", isOn: $draft.readOnly)
                Toggle("Mount automatically when OpenMount starts", isOn: $draft.mountAtLogin)
                Toggle("Skip com.apple.* extended attributes", isOn: $draft.vfs.ignoreAppleXattr)
            }
            .disabled(applying)
            if let error {
                Text(error).font(.callout).foregroundColor(.red).textSelection(.enabled)
            }
            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                Button(applying ? "Cancel Wait" : "Cancel") {
                    if applying { mounts.cancelEject(drive) } else { dismiss() }
                }
                .disabled(applying && mounts.phase(for: drive.id) != .mounted)
                Button(mounts.phase(for: drive.id) == .mounted ? "Apply After Uploads" : "Save") {
                    Task { await apply() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(applying || draft == drive || mounts.phase(for: drive.id).isBusy)
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(applying)
    }

    private func apply() async {
        applying = true
        error = nil
        defer { applying = false }
        do {
            if try await mounts.applyMountOptions(draft) {
                dismiss()
            } else {
                error = mounts.runtime(for: drive.id).lastError
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct UploadQueueSheet: View {
    let drive: CloudDrive
    @EnvironmentObject private var mounts: MountManager
    @Environment(\.dismiss) private var dismiss
    @ViewState private var items: [VFSQueueEntry] = []
    @ViewState private var loaded = false
    @ViewState private var error: String?

    private var runtime: DriveRuntime { mounts.runtime(for: drive.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Upload Queue").font(.headline)
                    Text(drive.name).font(.callout).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
            }
            if let status = runtime.uploadStatus, status.outOfSpace || status.errors > 0 {
                Label(
                    status.outOfSpace ? "Cache disk full" : "\(status.errors) cache errors",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
            }
            queueContent
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Divider()
            HStack {
                if runtime.waitingToEject {
                    Button("Cancel Scheduled Eject") { mounts.cancelEject(drive) }
                } else {
                    Button("Eject After Uploads") { mounts.requestEject(drive) }
                        .disabled(runtime.phase != .mounted)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 500)
        .task {
            while !Task.isCancelled {
                do {
                    items = try await mounts.uploadQueue(for: drive)
                    error = nil
                    loaded = true
                } catch {
                    self.error = error.localizedDescription
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    @ViewBuilder
    private var queueContent: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(14)
        } else if !loaded {
            ProgressView("Loading uploads…")
                .padding(14)
        } else if items.isEmpty {
            Label("No files in the write-back queue", systemImage: "tray")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(14)
        } else {
            List(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).textSelection(.enabled)
                    let state = item.uploading ? "Uploading" : (item.tries > 0 ? "Waiting to retry" : "Waiting")
                    Text("\(state) · \(SizeFormatter.string(fromBytes: item.size))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let reason = mounts.uploadError(for: item.name, drive: drive) {
                        Text(reason).font(.caption).textSelection(.enabled)
                    }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .frame(height: 208)
        }
    }
}

struct BatchAuditSheet: View {
    let drive: CloudDrive
    @EnvironmentObject private var store: ConfigStore
    @EnvironmentObject private var mounts: MountManager
    @EnvironmentObject private var rclone: RcloneService
    @Environment(\.dismiss) private var dismiss
    @ViewState private var local: URL?
    @ViewState private var remoteFolder: String?
    @ViewState private var audit: BatchAudit?
    @ViewState private var error: String?
    @ViewState private var working = false
    @ViewState private var confirmUpload = false

    private var remoteTarget: String? {
        guard let remoteFolder else { return nil }
        guard !remoteFolder.isEmpty else { return drive.mountedRemote }
        return drive.mountedRemote + (drive.mountedRemote.hasSuffix(":") ? "" : "/") + remoteFolder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare Uploaded Files — \(drive.name)").font(.headline)
            LabeledRow("Local original folder") {
                Button(local?.path ?? "Choose…", action: chooseLocal).lineLimit(1)
            }
            LabeledRow("Folder on \(drive.name)") {
                Button(remoteFolder.map { $0.isEmpty ? "/" : $0 } ?? "Choose…", action: chooseRemote)
                    .lineLimit(1)
            }
            Text("Compares relative file names and sizes. Remote-only files are left in place.")
                .font(.caption).foregroundColor(.secondary)
            if let error {
                Text(error).foregroundColor(.red).textSelection(.enabled)
            }
            if let audit {
                Text("\(audit.matchingCount)/\(audit.localCount) size matches · \(audit.missing.count) missing · \(audit.mismatched.count) size differences")
                    .font(.callout.weight(.medium))
                List {
                    Section("Missing on server") {
                        ForEach(audit.missing, id: \.path) { Text($0.path).textSelection(.enabled) }
                    }
                    Section("Size differs or name is ambiguous") {
                        ForEach(audit.mismatched, id: \.path) { Text($0.path).textSelection(.enabled) }
                    }
                }
            }
            Spacer(minLength: 0)
            HStack {
                if working { ProgressView().controlSize(.small) }
                Button("Compare") { Task { await run(upload: false) } }
                    .disabled(working || local == nil || remoteTarget == nil)
                if !drive.readOnly {
                    Button("Upload Missing…") { confirmUpload = true }
                        .disabled(working || audit?.missing.isEmpty != false)
                }
                Spacer()
                Button("Close") { dismiss() }.disabled(working)
            }
        }
        .padding(18)
        .frame(width: 560, height: 450)
        .interactiveDismissDisabled(working)
        .confirmationDialog("Upload missing files to \(drive.name)?", isPresented: $confirmUpload, titleVisibility: .visible) {
            Button("Upload \(audit?.missing.count ?? 0) Missing Files") { Task { await run(upload: true) } }
        } message: {
            Text("Any files already on the server will be skipped. The comparison will run again when the upload finishes.")
        }
    }

    private func chooseLocal() {
        guard !working, let folder = FolderPicker.choose(title: "Choose Local Original Folder") else { return }
        guard !store.drives.contains(where: { MountManager.relativeFolderPath(folder, mountPath: $0.mountPath) != nil }) else {
            error = "Choose the source folder on your Mac."
            return
        }
        local = folder
        audit = nil
        error = nil
    }

    private func chooseRemote() {
        guard !working, let root = drive.folderURL(relativePath: ""),
              let folder = FolderPicker.choose(title: "Choose Folder on \(drive.name)", initial: root) else { return }
        guard let path = MountManager.relativeFolderPath(folder, mountPath: drive.mountPath) else {
            error = "Choose a folder inside \(drive.name)."
            return
        }
        remoteFolder = path
        audit = nil
        error = nil
    }

    private func run(upload: Bool) async {
        guard !working, let local, let remoteTarget else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            if upload, let audit {
                try await mounts.uploadMissing(audit.missing, from: local, to: remoteTarget, on: drive)
                if let path = remoteFolder, let folder = drive.folderURL(relativePath: path) {
                    try? await mounts.refreshFolder(folder, on: drive)
                }
            }
            audit = try await rclone.auditBatch(local: local, remote: remoteTarget)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
