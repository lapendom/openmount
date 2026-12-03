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
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Mount Options", subtitle: drive.name, systemImage: "slider.horizontal.3")
                .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    mountOptions
                    Divider()
                    cacheOptions
                    Divider()
                    driveBehavior
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .frame(height: 336)
            .disabled(applying)
            Divider()
            footer
        }
        .frame(width: 496)
        .interactiveDismissDisabled(applying)
    }

    private var willRemount: Bool {
        mounts.phase(for: drive.id) == .mounted
            && (draft.backend != drive.backend || draft.vfs != drive.vfs || draft.readOnly != drive.readOnly)
    }

    private var mountOptions: some View {
        VStack(spacing: 6) {
            LabeledRow("Mount engine") {
                Picker("Mount engine", selection: $draft.backend) {
                    ForEach(MountBackend.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .frame(width: 222, alignment: .trailing)
            }
            LabeledRow("Streaming preset") {
                Picker("Streaming preset", selection: $draft.vfs.cacheMode) {
                    ForEach(VFSMode.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .frame(width: 222, alignment: .trailing)
            }
        }
    }

    private var cacheOptions: some View {
        VStack(spacing: 3) {
            cacheSetting("Directory cache", unit: "min", value: $draft.vfs.dirCacheTimeMinutes, in: 1...1440)
            cacheSetting("Write-back delay", unit: "s", value: $draft.vfs.writeBackSeconds, in: 0...600)
            cacheSetting("Cache limit", unit: "GB", value: Binding(
                get: { draft.vfs.cacheMaxSizeGB ?? 5 },
                set: { draft.vfs.cacheMaxSizeGB = $0 }
            ), in: 1...500)
            cacheSetting("Cache age", unit: "h", value: Binding(
                get: { draft.vfs.cacheMaxAgeHours ?? 24 },
                set: { draft.vfs.cacheMaxAgeHours = $0 }
            ), in: 1...720)
        }
    }

    private func cacheSetting(
        _ title: String,
        unit: String,
        value: Binding<Int>,
        in range: ClosedRange<Int>
    ) -> some View {
        let readout = "\(value.wrappedValue) \(unit)"
        return LabeledRow(title) {
            HStack(spacing: 10) {
                Text(readout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Stepper(title, value: value, in: range)
                    .labelsHidden()
                    .accessibilityValue(readout)
            }
            .fixedSize()
        }
    }

    private var driveBehavior: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Read-only mount", isOn: $draft.readOnly)
            Toggle("Mount when OpenMount starts", isOn: $draft.mountAtLogin)
            Toggle("Skip com.apple.* extended attributes", isOn: $draft.vfs.ignoreAppleXattr)
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .help(error)
            }
            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                Button(applying ? "Cancel Wait" : "Cancel") {
                    if applying { mounts.cancelEject(drive) } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(applying && mounts.phase(for: drive.id) != .mounted)
                Button(willRemount ? "Apply After Uploads" : "Save") {
                    Task { await apply() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(applying || draft == drive || mounts.phase(for: drive.id).isBusy)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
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
            SheetHeader(title: "Upload Queue", subtitle: drive.name, systemImage: "arrow.up.circle.fill")
            if let status = runtime.uploadStatus, status.outOfSpace || status.errors > 0 {
                let alertText = [
                    status.outOfSpace ? "Cache disk full" : nil,
                    status.errors > 0 ? "\(status.errors) cache errors" : nil,
                ].compactMap { $0 }.joined(separator: " · ")
                Label(alertText, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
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
        .task(id: runtime.phase) {
            guard runtime.phase == .mounted else {
                items = []
                loaded = true
                error = runtime.phase == .unmounted ? "Drive is not mounted." : nil
                return
            }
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
    @ViewState private var activeTask: Task<Void, Never>?
    @ViewState private var confirmUpload = false
    @ViewState private var uploadConfirmation: UUID?

    private var remoteTarget: String? {
        guard let remoteFolder else { return nil }
        guard !remoteFolder.isEmpty else { return drive.mountedRemote }
        return drive.mountedRemote + (drive.mountedRemote.hasSuffix(":") ? "" : "/") + remoteFolder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(
                title: "Compare Uploaded Files",
                subtitle: drive.name,
                systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard"
            )
            .padding(.bottom, 2)
            LabeledRow("Local original folder") {
                Button(action: chooseLocal) {
                    Text(local?.path ?? "Choose…")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: 310, alignment: .trailing)
                .help(local?.path ?? "Choose local folder")
                .disabled(working)
            }
            LabeledRow("Folder on \(drive.name)") {
                Button(action: chooseRemote) {
                    Text(remoteFolder.map { $0.isEmpty ? "/" : $0 } ?? "Choose…")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: 310, alignment: .trailing)
                .help(remoteFolder.map { $0.isEmpty ? "/" : $0 } ?? "Choose remote folder")
                .disabled(working)
            }
            Text("Compares relative file names and byte sizes. Remote-only files are left untouched.")
                .font(.caption).foregroundColor(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let audit {
                Text("\(audit.matchingCount)/\(audit.localCount) size matches · \(audit.missing.count) missing · \(audit.mismatched.count) size differences")
                    .font(.callout.weight(.medium))
                if audit.missing.isEmpty && audit.mismatched.isEmpty {
                    Label("All \(audit.localCount) files match the server.", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    List {
                        if !audit.missing.isEmpty {
                            Section("Missing on server (\(audit.missing.count))") {
                                ForEach(audit.missing, id: \.path) { Text($0.path).textSelection(.enabled) }
                            }
                        }
                        if !audit.mismatched.isEmpty {
                            Section("Size differs or name is ambiguous (\(audit.mismatched.count))") {
                                ForEach(audit.mismatched, id: \.path) { Text($0.path).textSelection(.enabled) }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                if working {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { cancelWork() }
                }
                Button("Compare") { startRun() }
                    .disabled(working || local == nil || remoteTarget == nil)
                if !drive.readOnly {
                    Button("Upload Missing…") { prepareUpload() }
                        .disabled(working || audit?.missing.isEmpty != false)
                }
                Spacer()
                Button("Close") { dismiss() }.disabled(working)
            }
        }
        .padding(18)
        .frame(width: 560, height: 460)
        .interactiveDismissDisabled(working)
        .onDisappear { activeTask?.cancel() }
        .confirmationDialog(
            "Upload missing files to \(drive.name)?",
            isPresented: $confirmUpload,
            titleVisibility: .visible,
            presenting: uploadConfirmation
        ) { confirmation in
            Button("Upload \(audit?.missing.count ?? 0) Missing Files") {
                startRun(confirmation: confirmation)
            }
            Button("Cancel", role: .cancel) {
                if uploadConfirmation == confirmation { uploadConfirmation = nil }
            }
        } message: { _ in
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
        uploadConfirmation = nil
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
        uploadConfirmation = nil
        error = nil
    }

    private func prepareUpload() {
        guard !working, !confirmUpload, audit?.missing.isEmpty == false else { return }
        uploadConfirmation = UUID()
        confirmUpload = true
    }

    private func startRun(confirmation: UUID? = nil) {
        guard !working, let local, let remoteTarget else { return }
        let files: [BatchFile]?
        if let confirmation {
            guard uploadConfirmation == confirmation, let missing = audit?.missing, !missing.isEmpty else { return }
            files = missing
        } else {
            files = nil
        }

        // Consume this confirmation before starting the asynchronous operation.
        uploadConfirmation = nil
        audit = nil
        working = true
        error = nil
        activeTask = Task { await run(local: local, remoteTarget: remoteTarget, files: files) }
    }

    private func cancelWork() {
        activeTask?.cancel()
    }

    private func run(local: URL, remoteTarget: String, files: [BatchFile]?) async {
        defer {
            working = false
            activeTask = nil
        }
        do {
            if let files {
                try await mounts.uploadMissing(files, from: local, to: remoteTarget, on: drive)
                if let path = remoteFolder, let folder = drive.folderURL(relativePath: path) {
                    try? await mounts.refreshFolder(folder, on: drive)
                }
            }
            audit = try await rclone.auditBatch(local: local, remote: remoteTarget)
        } catch is CancellationError {
            // Cancelled by user.
        } catch {
            self.error = files == nil
                ? error.localizedDescription
                : "\(error.localizedDescription)\nCompare again before retrying."
        }
    }
}
