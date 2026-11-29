import SwiftUI
import AppKit

// MARK: - Wizard state

struct WizardState {
    enum Step: Int, CaseIterable {
        case provider = 0
        case account = 1
        case options = 2
        case encryption = 3
        case review = 4

        var title: String {
            switch self {
            case .provider: return "Choose a provider"
            case .account: return "Connect your account"
            case .options: return "Drive options"
            case .encryption: return "Encryption"
            case .review: return "Review and save"
            }
        }
    }

    var step: Step = .provider
    var provider: ProviderKind = .googleDrive
    var volumeName: String = ""
    var useCustomMountPath = false
    var customMountPath = ""
    var credentials: [String: String] = [:]
    var s3IsAWS = true
    var oauthToken: String?
    var readOnly = false
    var mountAtLogin = true
    var backend: MountBackend = .auto
    var vfs = VFSSettings()
    var showAdvanced = false
    var cryptEnabled = false
    var cryptFilenameEncryption = FilenameEncryption.standard
    var cryptDirectoryNames = true
    var cryptPassword = ""
    var cryptSalt = ""
    var cryptUseSalt = false
    var extraArguments = ""
    var mountNow = true
    /// Base remote created during this wizard run (cleaned up on cancel).
    var createdRemoteName: String?
}

enum WizardError: LocalizedError {
    case noToken
    case validation(String)

    var errorDescription: String? {
        switch self {
        case .noToken:
            return "Sign in first - the OAuth token is missing."
        case .validation(let message):
            return message
        }
    }
}

enum TestState: Equatable {
    case notRun
    case running
    case passed
    case failed(String)
}

// MARK: - Add connection wizard

/// Guided setup: provider -> sign-in (OAuth browser flow or credentials) ->
/// mount options -> optional rclone crypt overlay -> test and save. No
/// terminal required.
struct AddConnectionView: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var mounts: MountManager
    @EnvironmentObject var rclone: RcloneService
    @EnvironmentObject var oauth: OAuthService
    @EnvironmentObject var dependencies: DependencyManager
    @Environment(\.dismiss) private var dismiss

    @State private var state = WizardState()
    @State private var oauthRunning = false
    @State private var testState = TestState.notRun
    @State private var errorMessage: String?
    @State private var saved = false
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch state.step {
                case .provider: providerStep
                case .account: accountStep
                case .options: optionsStep
                case .encryption: encryptionStep
                case .review: reviewStep
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 600, minHeight: 560)
        .alert("Something went wrong", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onDisappear {
            if !saved {
                Task { await cleanupOnCancel() }
            }
        }
    }

    // MARK: Header / footer

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.step.title).font(.title3.weight(.semibold))
                Text("Step \(state.step.rawValue + 1) of \(WizardState.Step.allCases.count)")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Button("Cancel") {
                Task {
                    await cleanupOnCancel()
                    dismiss()
                }
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    private var footer: some View {
        HStack {
            if state.step != .provider {
                Button("Back") {
                    state.step = WizardState.Step(rawValue: state.step.rawValue - 1) ?? .provider
                }
            }
            Spacer()
            if working {
                ProgressView().controlSize(.small).padding(.trailing, 8)
            }
            if state.step == .review {
                Button("Add Drive") {
                    Task { await save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canContinue || working)
            } else {
                Button("Continue") {
                    if state.step == .account { state.step = .options }
                    else if state.step == .provider { state.step = .account }
                    else if state.step == .options { state.step = .encryption }
                    else if state.step == .encryption { state.step = .review }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canContinue)
            }
        }
        .padding(16)
    }

    private var canContinue: Bool {
        switch state.step {
        case .provider:
            return true
        case .account:
            if state.provider.authKind == .oauth {
                return state.oauthToken != nil && !oauthRunning
            }
            return missingRequiredFields.isEmpty
        case .options:
            return VolumeNameSanitizer.sanitize(effectiveVolumeName) != "Drive" || !state.volumeName.isEmpty
        case .encryption:
            if state.cryptEnabled {
                return !state.cryptPassword.isEmpty
                    && (!state.cryptUseSalt || !state.cryptSalt.isEmpty)
            }
            return true
        case .review:
            return true
        }
    }

    private var effectiveVolumeName: String {
        let base = state.volumeName.isEmpty ? state.provider.displayName : state.volumeName
        return VolumeNameSanitizer.sanitize(base)
    }

    private var missingRequiredFields: [ProviderField] {
        state.provider.fields.filter { field in
            !field.isOptional && (state.credentials[field.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    // MARK: Step 1 - provider

    private var providerStep: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(ProviderKind.allCases) { provider in
                    ProviderCard(provider: provider, isSelected: state.provider == provider) {
                        state.provider = provider
                    }
                }
                Text("Every drive mounts as a real volume under /Volumes - no full-disk syncing, files stream on demand.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 6)
            }
            .padding(16)
        }
    }

    // MARK: Step 2 - account

    private var accountStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if state.provider.authKind == .oauth {
                    OAuthPane(
                        provider: state.provider,
                        token: state.oauthToken,
                        running: oauthRunning,
                        onStart: { startOAuth() },
                        onCancel: { oauth.cancel() }
                    )
                } else {
                    credentialsForm
                }
            }
            .padding(16)
        }
    }

    private var credentialsForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.provider == .s3 {
                LabeledRow("Service") {
                    Picker("", selection: $state.s3IsAWS) {
                        Text("AWS S3").tag(true)
                        Text("S3-compatible (Wasabi, MinIO, ...)").tag(false)
                    }
                    .pickerStyle(.menu)
                    .frame(width: 280)
                }
                .padding(.bottom, 4)
            }

            ForEach(state.provider.fields) { field in
                LabeledRow(field.title) {
                    credentialField(field)
                }
            }

            if !missingRequiredFields.isEmpty {
                Text("Required: \(missingRequiredFields.map(\.title).joined(separator: ", "))")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            if state.provider == .sftp {
                Text("Tip: if you use ssh-agent, password and key file can stay empty.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func credentialField(_ field: ProviderField) -> some View {
        switch field.kind {
        case .text:
            TextField(field.placeholder, text: binding(field.key))
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
        case .secret:
            SecureField(field.placeholder, text: binding(field.key))
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
        case .number:
            TextField(field.placeholder, text: binding(field.key))
                .textFieldStyle(.roundedBorder)
                .frame(width: 100)
        case .path:
            HStack {
                TextField(field.placeholder, text: binding(field.key))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                Button("Browse") { chooseKeyFile(for: field) }
            }
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(
            get: { state.credentials[key] ?? "" },
            set: { state.credentials[key] = $0 }
        )
    }

    private func chooseKeyFile(for field: ProviderField) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            state.credentials[field.key] = url.path
        }
    }

    // MARK: OAuth

    private func startOAuth() {
        oauthRunning = true
        errorMessage = nil
        Task {
            do {
                let token = try await oauth.authorize(provider: state.provider, rclone: rclone)
                state.oauthToken = token
            } catch {
                errorMessage = error.localizedDescription
            }
            oauthRunning = false
        }
    }

    // MARK: Step 3 - options

    private var optionsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                LabeledRow("Drive name", footnote: "Shown in Finder; mounts at \(mountPathPreview)") {
                    TextField("Google Drive", text: $state.volumeName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                }
                LabeledRow("Custom mount path", footnote: "Leave off to mount under /Volumes (first mount asks for your Mac password once).") {
                    HStack {
                        Toggle("", isOn: $state.useCustomMountPath)
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                        TextField("/Users/you/mounts/drive", text: $state.customMountPath)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                            .disabled(!state.useCustomMountPath)
                    }
                }
                LabeledRow("Mount engine", footnote: state.backend.explanation) {
                    Picker("", selection: $state.backend) {
                        ForEach(MountBackend.allCases) { backend in
                            Text(backend.displayName).tag(backend)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 200)
                }
                Toggle("Read-only mount", isOn: $state.readOnly)
                Toggle("Mount automatically when OpenMount starts", isOn: $state.mountAtLogin)

                Divider()

                LabeledRow("Streaming preset (VFS cache)", footnote: selectedModeExplanation) {
                    Picker("", selection: $state.vfs.cacheMode) {
                        ForEach(VFSMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }

                DisclosureGroup("Advanced cache and transfer settings", isExpanded: $state.showAdvanced) {
                    VStack(alignment: .leading, spacing: 10) {
                        Stepper(value: Binding(
                            get: { state.vfs.cacheMaxSizeGB ?? 5 },
                            set: { state.vfs.cacheMaxSizeGB = $0 }
                        ), in: 1...500) {
                            Text("Max cache size: \(state.vfs.cacheMaxSizeGB ?? 0) GB")
                        }
                        Stepper(value: Binding(
                            get: { state.vfs.cacheMaxAgeHours ?? 24 },
                            set: { state.vfs.cacheMaxAgeHours = $0 }
                        ), in: 1...720) {
                            Text("Cache max age: \(state.vfs.cacheMaxAgeHours ?? 0) h")
                        }
                        Stepper(value: $state.vfs.readChunkSizeMB, in: 4...256, step: 4) {
                            Text("Read chunk size: \(state.vfs.readChunkSizeMB) MB")
                        }
                        Stepper(value: Binding(
                            get: { state.vfs.readAheadMB ?? 256 },
                            set: { state.vfs.readAheadMB = $0 }
                        ), in: 0...1024, step: 32) {
                            Text("Read ahead: \(state.vfs.readAheadMB ?? 0) MB (full mode)")
                        }
                        Toggle("Skip com.apple.* extended attributes", isOn: $state.vfs.ignoreAppleXattr)
                        LabeledRow("Extra rclone flags", footnote: "Whitespace separated; appended verbatim to the mount command.") {
                            TextField("--vfs-read-chunk-streams 4", text: $state.extraArguments)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                        }
                    }
                    .padding(.top, 6)
                }
            }
            .padding(16)
        }
    }

    private var selectedModeExplanation: String {
        state.vfs.cacheMode.explanation
    }

    private var mountPathPreview: String {
        if state.useCustomMountPath, !state.customMountPath.isEmpty {
            return state.customMountPath
        }
        return "/Volumes/\(store.uniqueVolumeName(base: effectiveVolumeName))"
    }

    // MARK: Step 4 - encryption

    private var encryptionStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Encrypt this drive (rclone crypt)", isOn: $state.cryptEnabled)
                if state.cryptEnabled {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            LabeledRow("File name handling", footnote: "How file names appear in the cloud.") {
                                Picker("", selection: $state.cryptFilenameEncryption) {
                                    ForEach(FilenameEncryption.allCases) { mode in
                                        Text(mode.displayName).tag(mode)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(width: 280)
                            }
                            Toggle("Encrypt directory names", isOn: $state.cryptDirectoryNames)
                            Divider()
                            LabeledRow("Password", footnote: "Client-side encryption. Files are unreadable in the cloud without it.") {
                                SecureField("Password", text: $state.cryptPassword)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 240)
                            }
                            HStack {
                                Button("Generate Strong Password") {
                                    state.cryptPassword = Self.generatePassword()
                                }
                            }
                            Toggle("Use a file-name salt (password2)", isOn: $state.cryptUseSalt)
                            if state.cryptUseSalt {
                                LabeledRow("Salt") {
                                    SecureField("Optional salt", text: $state.cryptSalt)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 240)
                                }
                            }
                        }
                    }
                    Label("Keep these passwords safe - they CANNOT be recovered or reset. Losing them makes the drive's contents permanently unreadable.", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .padding(.top, 4)
                }
            }
            .padding(16)
        }
    }

    private static func generatePassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return UUID().uuidString
        }
        let alphabet = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        return String(bytes.compactMap { alphabet[alphabet.index(alphabet.startIndex, offsetBy: Int($0) % alphabet.count)] })
    }

    // MARK: Step 5 - review

    private var reviewStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        reviewRow("Provider", state.provider.displayName)
                        reviewRow("Volume", mountPathPreview)
                        reviewRow("Engine", state.backend.displayName)
                        reviewRow("Streaming", state.vfs.cacheMode.displayName +
                            (state.vfs.cacheMaxSizeGB.map { " - cache cap \($0) GB" } ?? ""))
                        if state.readOnly { reviewRow("Access", "Read-only") }
                        if state.mountAtLogin { reviewRow("Start", "Mounts at login") }
                        if state.cryptEnabled {
                            reviewRow("Encryption", "rclone crypt - \(state.cryptFilenameEncryption.displayName)")
                        }
                    }
                }
                .padding(.bottom, 4)

                HStack {
                    Button(testButtonTitle) {
                        Task { await runTest() }
                    }
                    .disabled(working)
                    switch testState {
                    case .notRun: EmptyView()
                    case .running: ProgressView().controlSize(.small)
                    case .passed:
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    case .failed(let message):
                        Label(message, systemImage: "xmark.circle.fill")
                            .foregroundColor(.red)
                            .lineLimit(2)
                    }
                    Spacer()
                }

                Text("Testing signs in, lists the root folder, and (for OAuth) refreshes the token - it verifies everything end to end before the drive is saved.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()
                Toggle("Mount now", isOn: $state.mountNow)
            }
            .padding(16)
        }
    }

    private var testButtonTitle: String {
        switch testState {
        case .running: return "Testing ..."
        case .passed: return "Test Again"
        default: return "Test Connection"
        }
    }

    private func reviewRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).frame(width: 90, alignment: .leading).foregroundColor(.secondary)
            Text(value)
            Spacer()
        }
        .font(.callout)
    }

    // MARK: Actions

    private func runTest() async {
        testState = .running
        working = true
        defer { working = false }
        do {
            let remoteName = try await ensureRemoteCreated()
            try await rclone.testConnection(remote: remoteName + ":")
            testState = .passed
        } catch {
            testState = .failed(cleanError(error))
        }
    }

    private func save() async {
        working = true
        defer { working = false }
        do {
            let remoteName = try await ensureRemoteCreated()

            var crypt: CryptSettings?
            if state.cryptEnabled {
                crypt = CryptSettings(
                    filenameEncryption: state.cryptFilenameEncryption,
                    directoryNameEncryption: state.cryptDirectoryNames,
                    usesFilenameSalt: state.cryptUseSalt && !state.cryptSalt.isEmpty
                )
                var cryptParameters: [String: String] = [
                    "remote": "\(remoteName):",
                    "filename_encryption": state.cryptFilenameEncryption.rawValue,
                    "directory_name_encryption": state.cryptDirectoryNames ? "true" : "false",
                ]
                cryptParameters["password"] = try await rclone.obscure(state.cryptPassword)
                if state.cryptUseSalt, !state.cryptSalt.isEmpty {
                    cryptParameters["password2"] = try await rclone.obscure(state.cryptSalt)
                }
                try await rclone.configCreate(
                    name: remoteName + "_crypt",
                    type: "crypt",
                    parameters: cryptParameters,
                    obscure: true
                )
            }

            let volumeName = store.uniqueVolumeName(base: effectiveVolumeName)
            let mountPath: String
            if state.useCustomMountPath, !state.customMountPath.trimmingCharacters(in: .whitespaces).isEmpty {
                mountPath = state.customMountPath.trimmingCharacters(in: .whitespaces)
            } else {
                mountPath = "/Volumes/\(volumeName)"
            }

            var drive = CloudDrive(name: volumeName, remoteName: remoteName, provider: state.provider, mountPath: mountPath)
            drive.backend = state.backend
            drive.readOnly = state.readOnly
            drive.mountAtLogin = state.mountAtLogin
            drive.vfs = state.vfs
            drive.crypt = crypt
            drive.extraArguments = state.extraArguments.trimmingCharacters(in: .whitespaces)
            store.upsert(drive)

            saved = true
            if state.mountNow {
                let savedDrive = drive
                Task { await mounts.mount(savedDrive) }
            }
            dismiss()
        } catch {
            errorMessage = cleanError(error)
        }
    }

    /// Creates the base rclone remote (once) so it can be tested before the
    /// drive is saved. Cleaned up again if the wizard is cancelled.
    private func ensureRemoteCreated() async throws -> String {
        if let existing = state.createdRemoteName {
            return existing
        }
        let remoteName = store.uniqueRemoteName(base: effectiveVolumeName)

        var parameters: [String: String] = [:]
        switch state.provider {
        case .googleDrive, .oneDrive, .dropbox:
            guard let token = state.oauthToken else { throw WizardError.noToken }
            parameters["token"] = token
        case .s3:
            parameters["provider"] = state.s3IsAWS ? "AWS S3" : "Other"
            for (key, value) in trimmedCredentials() {
                parameters[key] = value
            }
        case .sftp:
            var creds = trimmedCredentials()
            if let keyFile = creds.removeValue(forKey: "key_file"), !keyFile.isEmpty {
                creds["key_file"] = (keyFile as NSString).expandingTildeInPath
            }
            parameters = creds
        }

        try await rclone.configCreate(
            name: remoteName,
            type: state.provider.rcloneType,
            parameters: parameters,
            obscure: state.provider == .sftp
        )
        state.createdRemoteName = remoteName
        return remoteName
    }

    private func trimmedCredentials() -> [String: String] {
        state.credentials.compactMapValues { value in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private func cleanupOnCancel() async {
        guard let name = state.createdRemoteName else { return }
        try? await rclone.configDelete(name: name)
        try? await rclone.configDelete(name: name + "_crypt")
        state.createdRemoteName = nil
    }

    private func cleanError(_ error: Error) -> String {
        let message = error.localizedDescription
        // rclone failures echo the command; strip the config path noise.
        return message.replacingOccurrences(of: rclone.configURL.path, with: "rclone.conf")
    }
}

// MARK: - OAuth pane

struct OAuthPane: View {
    let provider: ProviderKind
    let token: String?
    let running: Bool
    let onStart: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ProviderIcon(provider: provider, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName).font(.title3.weight(.semibold))
                    Text(provider.shortDescription)
                        .font(.caption).foregroundColor(.secondary)
                }
            }

            if token != nil {
                Label("Signed in - account authorized", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.callout)
                Button("Sign in again") { onStart() }
                    .disabled(running)
            } else if running {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for you to finish signing in ...")
                    }
                    Text("Your browser has opened the \(provider.displayName) sign-in page. Complete it there, and this window will continue automatically.")
                        .font(.caption).foregroundColor(.secondary)
                    Button("Cancel sign-in") { onCancel() }
                }
            } else {
                Button {
                    onStart()
                } label: {
                    Label("Sign in with \(provider.displayName)", systemImage: "safari")
                        .padding(.horizontal, 6)
                }
                .controlSize(.large)
                Text("Opens your browser for the official sign-in flow. OpenMount never sees your password; it only stores the resulting access token in your local rclone config (mode 600).")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}
