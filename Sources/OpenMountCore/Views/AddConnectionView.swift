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
    /// Optional subfolder of the account to mount instead of the root.
    var remotePath: String = ""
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

    // MARK: Multi-account state

    /// Remote section reused from an already-configured account: no new
    /// sign-in, and the wizard never creates or deletes it. Several
    /// drives may share one section.
    var reusedRemoteName: String?
    /// A remote created earlier in this run whose account material
    /// changed underneath (re-sign-in, provider switch, credential
    /// edit); the next ensureRemoteCreated deletes it before creating a
    /// fresh one, so a saved drive can never mount a stale token.
    var staleRemoteName: String?
    /// Crypt overlay section created by save(); tracked so cancel can
    /// clean it up precisely instead of guessing the name.
    var createdCryptRemoteName: String?
    /// Best-effort account identity (email) after sign-in, user-editable.
    var accountLabel: String?
    /// OneDrive's default drive, discovered right after sign-in. The
    /// onedrive backend hard-errors without drive_id/drive_type, so this
    /// is REQUIRED before the remote can be created (unlike the
    /// best-effort accountLabel).
    var oneDriveDrive: OneDriveDrive?

    var isReusingAccount: Bool { reusedRemoteName != nil }

    /// The remote section this run mounts through: the reused account's
    /// section when reusing, else the one created during this run.
    var effectiveRemoteName: String? {
        reusedRemoteName ?? createdRemoteName
    }

    /// Natural display label for credential providers (SFTP: user@host).
    /// Never a secret: the S3 access key never enters the model.
    var suggestedCredentialLabel: String? {
        guard provider == .sftp else { return nil }
        let user = credentials["user"]?.trimmingCharacters(in: .whitespaces) ?? ""
        let host = credentials["host"]?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !user.isEmpty, !host.isEmpty else { return nil }
        return "\(user)@\(host)"
    }

    /// Queues this run's created remote for deletion before the next
    /// creation (see staleRemoteName). No-op when nothing was created.
    mutating func invalidateCreatedRemote() {
        guard let name = createdRemoteName else { return }
        staleRemoteName = name
        createdRemoteName = nil
    }

    /// Switches to a different provider, resetting all provider-bound
    /// state (token, credentials, reuse selection, label) and queueing
    /// any created remote for deletion. Returns false, doing nothing,
    /// when the provider is unchanged.
    @discardableResult
    mutating func select(provider: ProviderKind) -> Bool {
        guard provider != self.provider else { return false }
        self.provider = provider
        oauthToken = nil
        credentials = [:]
        s3IsAWS = true
        reusedRemoteName = nil
        accountLabel = nil
        oneDriveDrive = nil
        invalidateCreatedRemote()
        return true
    }

    /// Whether a token captured for `provider` is still usable: the
    /// wizard's provider must not have changed while the browser flow
    /// was open - otherwise the token would be paired with a remote of
    /// the wrong type and sent to the wrong provider's identity API.
    func acceptsToken(for provider: ProviderKind) -> Bool {
        self.provider == provider
    }

    /// Whether the state is sufficient to create the provider's remote:
    /// OneDrive requires the discovered drive (rclone refuses to mount
    /// without drive_id/drive_type); every other provider just needs its
    /// auth material, which ensureRemoteCreated checks separately.
    var canCreateRemote: Bool {
        provider != .oneDrive || oneDriveDrive != nil
    }
}

enum WizardError: LocalizedError {
    case noToken
    case oneDriveDiscovery
    case providerChanged(signedIn: ProviderKind, current: ProviderKind)
    case validation(String)

    var errorDescription: String? {
        switch self {
        case .noToken:
            return "Sign in first - the OAuth token is missing."
        case .oneDriveDiscovery:
            return "Could not look up your OneDrive drive (the connection needs it). Check the network, then sign in again."
        case .providerChanged(let signedIn, let current):
            return "You signed in with \(signedIn.displayName), but the wizard now targets \(current.displayName). Start the \(current.displayName) sign-in again."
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

    @ViewState private var state = WizardState()
    @ViewState private var oauthRunning = false
    @ViewState private var testState = TestState.notRun
    @ViewState private var errorMessage: String?
    @ViewState private var saved = false
    @ViewState private var working = false
    /// Set on cancel/dismiss: an in-flight sign-in Task must not create
    /// a remote for a wizard the user has already closed (it would
    /// leave an orphan section holding a live token).
    @ViewState private var cancelled = false
    @ViewState private var showCryptPassword = false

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
                cancelled = true
                oauth.cancel()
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
                cancelled = true
                oauth.cancel()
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
                return (state.reusedRemoteName != nil || state.oauthToken != nil) && !oauthRunning
            }
            return state.reusedRemoteName != nil || missingRequiredFields.isEmpty
        case .options:
            return !state.useCustomMountPath || !state.customMountPath.trimmingCharacters(in: .whitespaces).isEmpty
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
                        if state.select(provider: provider) {
                            // Switching providers mid-sign-in aborts the
                            // browser flow: its token would belong to the
                            // old provider (and startOAuth discards it).
                            oauth.cancel()
                            testState = .notRun
                        }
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
                accountPicker
                if state.isReusingAccount {
                    Label(reuseConfirmationText, systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.callout)
                } else if state.provider.authKind == .oauth {
                    OAuthPane(
                        provider: state.provider,
                        token: state.oauthToken,
                        accountLabel: state.accountLabel,
                        running: oauthRunning,
                        onStart: { startOAuth() },
                        onCancel: { oauth.cancel() }
                    )
                } else {
                    credentialsForm
                }
                accountLabelRow
            }
            .padding(16)
        }
    }

    /// Picker over the provider's already-configured accounts: picking
    /// one reuses its remote section (no second sign-in), the empty tag
    /// starts a fresh account.
    @ViewBuilder
    private var accountPicker: some View {
        let accounts = store.existingAccounts(for: state.provider)
        if !accounts.isEmpty {
            LabeledRow(
                state.provider.authKind == .oauth ? "Account" : "Connection",
                footnote: "Pick a saved sign-in to add another drive without authorizing again, or add a new one."
            ) {
                Picker("", selection: reuseSelection) {
                    Text(newAccountTitle).tag("")
                    ForEach(accounts) { account in
                        Text(accountPickerTitle(account)).tag(account.remoteName)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 280)
                .disabled(oauthRunning)
            }
        }
    }

    private var newAccountTitle: String {
        state.provider.authKind == .oauth
            ? "New account - sign in"
            : "New connection - enter credentials"
    }

    private func accountPickerTitle(_ account: ExistingAccount) -> String {
        var title = account.title
        if account.driveCount > 1 {
            title += " - \(account.driveCount) drives"
        }
        return title
    }

    private var reuseSelection: Binding<String> {
        Binding(
            get: { state.reusedRemoteName ?? "" },
            set: { selection in
                state.invalidateCreatedRemote()
                testState = .notRun
                if selection.isEmpty {
                    state.reusedRemoteName = nil
                    state.accountLabel = nil
                } else {
                    state.reusedRemoteName = selection
                    let account = store.existingAccounts(for: state.provider)
                        .first { $0.remoteName == selection }
                    state.accountLabel = account?.label
                }
            }
        )
    }

    private var reuseConfirmationText: String {
        let title = store.existingAccounts(for: state.provider)
            .first { $0.remoteName == state.reusedRemoteName }?.title
            ?? "the saved account"
        return "Reuses the saved sign-in for \(title) - no new authorization needed."
    }

    /// Editable account label, shown once an account context exists (a
    /// sign-in, a reused account, or complete credentials). Display
    /// metadata only; the identity email prefills it when known.
    @ViewBuilder
    private var accountLabelRow: some View {
        if hasAccountContext {
            LabeledRow(
                "Account label",
                footnote: "Shown next to the drive in the menu bar so multiple accounts stay distinguishable."
            ) {
                TextField(labelPlaceholder, text: accountLabelBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }
        }
    }

    private var hasAccountContext: Bool {
        state.isReusingAccount
            || state.oauthToken != nil
            || (state.provider.authKind == .credentials && missingRequiredFields.isEmpty)
    }

    private var labelPlaceholder: String {
        state.suggestedCredentialLabel ?? "e.g. Work, Personal"
    }

    private var accountLabelBinding: Binding<String> {
        Binding(
            get: { state.accountLabel ?? "" },
            set: { state.accountLabel = $0.isEmpty ? nil : $0 }
        )
    }

    private var credentialsForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.provider == .s3 {
                LabeledRow("Service") {
                    Picker("", selection: Binding(
                        get: { state.s3IsAWS },
                        set: { newValue in
                            if state.s3IsAWS != newValue {
                                state.s3IsAWS = newValue
                                invalidateInputs()
                            }
                        }
                    )) {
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
            set: { newValue in
                if state.credentials[key] != newValue {
                    state.credentials[key] = newValue
                    // Credentials feed the remote section directly: any
                    // edit after a test invalidates the created remote.
                    invalidateInputs()
                }
            }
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
            invalidateInputs()
        }
    }

    /// Any change to the material a remote would be created from
    /// (credentials, service kind) makes a previously tested remote
    /// stale: queue it for deletion and drop the test verdict.
    private func invalidateInputs() {
        state.invalidateCreatedRemote()
        testState = .notRun
    }

    // MARK: OAuth

    private func startOAuth() {
        oauthRunning = true
        errorMessage = nil
        // Captured up front: the provider the browser flow signs in
        // with. If the user switches providers while the browser is
        // open, the resulting token belongs to a different provider
        // than the remote that would be created for it - discard it.
        let signingInProvider = state.provider
        Task {
            do {
                let token = try await oauth.authorize(provider: signingInProvider, rclone: rclone)
                guard !cancelled else { return }
                guard state.acceptsToken(for: signingInProvider) else {
                    state.oauthToken = nil
                    throw WizardError.providerChanged(signedIn: signingInProvider, current: state.provider)
                }
                // A previously created remote holds the previous token:
                // queue it for deletion before anything else touches it.
                state.invalidateCreatedRemote()
                state.oauthToken = token
                state.reusedRemoteName = nil
                state.accountLabel = nil
                state.oneDriveDrive = nil
                testState = .notRun

                // OneDrive needs its drive discovered BEFORE the remote
                // is created: rclone's onedrive backend refuses to mount
                // without drive_id and drive_type. This is a hard error
                // (the remote would be unusable), with sign-in retry -
                // the token is discarded so the account step cannot
                // continue with a remote that can never mount.
                if signingInProvider == .oneDrive {
                    guard let accessToken = AccountIdentityResolver.parseAccessToken(from: token),
                          let drive = await AccountIdentityResolver.oneDriveDefaultDrive(accessToken: accessToken) else {
                        state.oauthToken = nil
                        throw WizardError.oneDriveDiscovery
                    }
                    state.oneDriveDrive = drive
                }

                // Create the remote immediately so the account can be
                // identified right after sign-in - the user must see
                // which account the browser actually picked.
                let remoteName = try await ensureRemoteCreated()
                state.accountLabel = await AccountIdentityResolver.resolve(
                    provider: state.provider,
                    remoteName: remoteName,
                    tokenJSON: token,
                    rclone: rclone
                )
            } catch OAuthError.cancelled {
                // User cancelled sign-in or closed the wizard.
            } catch is CancellationError {
                // Cancelled task.
            } catch {
                if !cancelled {
                    errorMessage = error.localizedDescription
                }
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
                LabeledRow("Remote folder", footnote: "Optional: mount only this folder of the account instead of its whole root (e.g. Photos). Combine with account reuse to expose different folders as separate drives.") {
                    TextField("Whole drive (root)", text: $state.remotePath)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                        .onChange(of: state.remotePath) { _ in testState = .notRun }
                }
                LabeledRow("Custom mount path", footnote: "Leave off to mount under /Volumes (first mount asks for your Mac password once).") {
                    HStack {
                        Toggle("", isOn: $state.useCustomMountPath)
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                        TextField("/Users/you/mounts/drive", text: $state.customMountPath)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 190)
                            .disabled(!state.useCustomMountPath)
                        Button("Browse…") { chooseCustomMountPath() }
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
                            Text("Max cache size: \(state.vfs.cacheMaxSizeGB ?? 5) GB")
                        }
                        Stepper(value: Binding(
                            get: { state.vfs.cacheMaxAgeHours ?? 24 },
                            set: { state.vfs.cacheMaxAgeHours = $0 }
                        ), in: 1...720) {
                            Text("Cache max age: \(state.vfs.cacheMaxAgeHours ?? 24) h")
                        }
                        Stepper(value: $state.vfs.readChunkSizeMB, in: 4...256, step: 4) {
                            Text("Read chunk size: \(state.vfs.readChunkSizeMB) MB")
                        }
                        Stepper(value: Binding(
                            get: { state.vfs.readAheadMB ?? 256 },
                            set: { state.vfs.readAheadMB = $0 }
                        ), in: 0...1024, step: 32) {
                            Text("Read ahead: \(state.vfs.readAheadMB ?? 256) MB (full mode)")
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

    private func chooseCustomMountPath() {
        let panel = NSOpenPanel()
        panel.title = "Choose Mount Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            state.customMountPath = url.path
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
                                HStack(spacing: 6) {
                                    Group {
                                        if showCryptPassword {
                                            TextField("Password", text: $state.cryptPassword)
                                        } else {
                                            SecureField("Password", text: $state.cryptPassword)
                                        }
                                    }
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 210)
                                    Button {
                                        showCryptPassword.toggle()
                                    } label: {
                                        Image(systemName: showCryptPassword ? "eye.slash" : "eye")
                                    }
                                    .buttonStyle(.borderless)
                                    .help(showCryptPassword ? "Hide password" : "Show password")
                                }
                            }
                            HStack {
                                Button("Generate Strong Password") {
                                    state.cryptPassword = Self.generatePassword()
                                }
                                Button("Copy") {
                                    let pasteboard = NSPasteboard.general
                                    pasteboard.clearContents()
                                    pasteboard.setString(state.cryptPassword, forType: .string)
                                }
                                .disabled(state.cryptPassword.isEmpty)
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
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let limit = 256 - (256 % alphabet.count)
        var result = ""
        while result.count < 24 {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                return UUID().uuidString
            }
            for byte in bytes where Int(byte) < limit {
                result.append(alphabet[Int(byte) % alphabet.count])
                if result.count == 24 { break }
            }
        }
        return result
    }

    // MARK: Step 5 - review

    private var reviewStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        reviewRow("Provider", state.provider.displayName)
                        if let account = reviewAccountLabel {
                            reviewRow("Account", account)
                        }
                        if let folder = sanitizedWizardRemotePath {
                            reviewRow("Folder", folder)
                        }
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

    /// The account label shown on the review summary: the user-edited
    /// label, else the natural credential-derived one.
    private var reviewAccountLabel: String? {
        if let custom = state.accountLabel?.trimmingCharacters(in: .whitespaces), !custom.isEmpty {
            return custom
        }
        return state.suggestedCredentialLabel
    }

    /// Wizard-side trimmed remote path (same rules as
    /// CloudDrive.sanitizedRemotePath).
    private var sanitizedWizardRemotePath: String? {
        let trimmed = state.remotePath.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? nil : trimmed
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
            // Test through the subfolder the drive will actually mount,
            // so a mistyped folder fails here instead of at mount time.
            try await rclone.testConnection(remote: remoteName + ":" + (sanitizedWizardRemotePath ?? ""))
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
            var cryptSectionName: String?
            if state.cryptEnabled {
                crypt = CryptSettings(
                    filenameEncryption: state.cryptFilenameEncryption,
                    directoryNameEncryption: state.cryptDirectoryNames,
                    usesFilenameSalt: state.cryptUseSalt && !state.cryptSalt.isEmpty
                )
                // The subfolder lives inside the overlay: the crypt
                // section wraps base:subpath, the drive mounts the
                // overlay itself.
                let basePath = remoteName + ":" + (sanitizedWizardRemotePath ?? "")
                var cryptParameters: [String: String] = [
                    "remote": basePath,
                    "filename_encryption": state.cryptFilenameEncryption.rawValue,
                    "directory_name_encryption": state.cryptDirectoryNames ? "true" : "false",
                ]
                cryptParameters["password"] = try await rclone.obscure(state.cryptPassword)
                if state.cryptUseSalt, !state.cryptSalt.isEmpty {
                    cryptParameters["password2"] = try await rclone.obscure(state.cryptSalt)
                }
                // One overlay section per drive: the drive stores the name,
                // so a second encrypted drive on the same account remote
                // never overwrites this one's overlay.
                let overlayName = store.uniqueCryptRemoteName(remoteName: remoteName)
                try await rclone.configCreate(
                    name: overlayName,
                    type: "crypt",
                    parameters: cryptParameters,
                    obscure: true
                )
                state.createdCryptRemoteName = overlayName
                cryptSectionName = overlayName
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
            drive.cryptSectionName = cryptSectionName
            drive.remotePath = sanitizedWizardRemotePath
            drive.extraArguments = state.extraArguments.trimmingCharacters(in: .whitespaces)
            if let custom = state.accountLabel?.trimmingCharacters(in: .whitespaces), !custom.isEmpty {
                drive.accountLabel = custom
            } else if let suggested = state.suggestedCredentialLabel {
                drive.accountLabel = suggested
            }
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

    /// Creates the base rclone remote (as soon as it is needed - at
    /// sign-in for identity resolution, at test, or at save) so it can
    /// be exercised before the drive is saved. Cleaned up again if the
    /// wizard is cancelled. Reused account sections are returned as-is
    /// and never created or deleted here.
    private func ensureRemoteCreated() async throws -> String {
        try await deleteStaleRemote()
        if let reused = state.reusedRemoteName { return reused }
        if let existing = state.createdRemoteName { return existing }
        let remoteName = store.uniqueRemoteName(base: effectiveVolumeName)

        var parameters: [String: String] = [:]
        switch state.provider {
        case .oneDrive:
            guard let token = state.oauthToken else { throw WizardError.noToken }
            // drive_id/drive_type are mandatory for onedrive (rclone
            // NewFs errors without them): a remote without them can
            // never mount, so refuse to create one.
            guard let drive = state.oneDriveDrive else { throw WizardError.oneDriveDiscovery }
            parameters["token"] = token
            parameters["drive_id"] = drive.id
            parameters["drive_type"] = drive.driveType
        case .googleDrive, .dropbox:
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

        // A leftover section with the same name (crashed run, manual edit)
        // must not be silently reused: delete it before creating.
        if await rclone.remoteExists(name: remoteName) {
            try? await rclone.configDelete(name: remoteName)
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

    /// Deletes a remote invalidated mid-run (its account material
    /// changed). The name is cleared only on success so a failed
    /// deletion is retried on the next attempt.
    private func deleteStaleRemote() async throws {
        guard let stale = state.staleRemoteName else { return }
        try await rclone.configDelete(name: stale)
        state.staleRemoteName = nil
    }

    private func trimmedCredentials() -> [String: String] {
        state.credentials.compactMapValues { value in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private func cleanupOnCancel() async {
        // Delete only what THIS run created: the base remote (created or
        // invalidated-stale) and the crypt overlay. A reused account
        // section belongs to other drives and is never touched.
        let reused = state.reusedRemoteName
        for name in [state.createdRemoteName, state.staleRemoteName, state.createdCryptRemoteName] {
            guard let name, name != reused else { continue }
            try? await rclone.configDelete(name: name)
        }
        state.createdRemoteName = nil
        state.staleRemoteName = nil
        state.createdCryptRemoteName = nil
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
    let accountLabel: String?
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
                if let accountLabel {
                    Label("Signed in as \(accountLabel)", systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.callout)
                } else {
                    Label("Signed in - account authorized", systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.callout)
                }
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
