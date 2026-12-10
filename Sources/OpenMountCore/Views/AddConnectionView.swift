// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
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
    /// Edit mode: the id of the drive being edited (guards the seed so
    /// onAppear re-fires are no-ops); nil in create mode.
    var editSeedDriveID: UUID?

    // MARK: Multi-account state

    /// Remote section reused from an already-configured account: no new
    /// sign-in, and the wizard never creates or deletes it. Several
    /// drives may share one section.
    var reusedRemoteName: String?
    /// True when the picked reuse target's rclone section is missing
    /// (config wiped, hand-edited, or a partial restore): the drive
    /// could never mount, so re-signing in is required to recreate it.
    var reuseMissingSection = false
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
    case missingRemoteSection(name: String)
    case providerChanged(signedIn: ProviderKind, current: ProviderKind)
    case validation(String)

    var errorDescription: String? {
        switch self {
        case .noToken:
            return "Sign in first - the OAuth token is missing."
        case .oneDriveDiscovery:
            return "Could not look up your OneDrive drive (the connection needs it). Check the network, then sign in again."
        case .missingRemoteSection(let name):
            return "The connection \"\(name)\" is missing from rclone.conf. Sign in again to recreate it, then retry."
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
    @ObservedObject var store: ConfigStore
    @ObservedObject var mounts: MountManager
    @ObservedObject var rclone: RcloneService
    @ObservedObject var oauth: OAuthService
    /// Session for the OneDrive drive discovery (tests inject a stubbed
    /// transport; production keeps the token-private ephemeral default).
    let resolverSession: URLSession
    @ObservedObject var dependencies: DependencyManager
    /// Edit mode: the drive being edited (nil = create mode). Supplied
    /// by the App's scene content (AppModel is App-side); seeded
    /// onAppear so an already-open window can be re-targeted.
    var editingTarget: CloudDrive?
    @Environment(\.dismiss) private var dismiss

    /// Test seam for the private-key file picker: NSOpenPanel.runModal
    /// blocks a headless probe process forever, so tests inject a closure
    /// returning a fixture URL instead (same doctrine as SystemBinaries).
    /// Production callers get the real panel via the init default.
    var pickKeyFile: () -> URL?
    var pickMountDirectory: () -> URL?

    @State private var state = WizardState()
    @State private var oauthRunning = false
    @State private var testState = TestState.notRun
    @State private var errorMessage: String?
    @State private var saved = false
    @State private var working = false
    /// Set on cancel/dismiss: an in-flight sign-in Task must not create
    /// a remote for a wizard the user has already closed (it would
    /// leave an orphan section holding a live token).
    @State private var cancelled = false
    /// The sign-in completion phase shown on the account step (D4: the
    /// post-browser work is silent otherwise).
    @State private var finishing: String?

    /// The state parameters exist for the probe harness (same approach
    /// as OnboardingView): @State storage is copy-local for view values
    /// rendered outside a SwiftUI hierarchy, so tests construct the view
    /// at each interesting state and assert its content instead of
    /// tapping into one. The defaults reproduce the previous initial
    /// values exactly.
    init(
        store: ConfigStore,
        mounts: MountManager,
        rclone: RcloneService,
        oauth: OAuthService,
        dependencies: DependencyManager,
        resolverSession: URLSession = AccountIdentityResolver.session,
        state: WizardState = WizardState(),
        oauthRunning: Bool = false,
        testState: TestState = .notRun,
        errorMessage: String? = nil,
        saved: Bool = false,
        working: Bool = false,
        cancelled: Bool = false,
        finishing: String? = nil,
        pickKeyFile: (() -> URL?)? = nil,
        pickMountDirectory: (() -> URL?)? = nil,
        editingTarget: CloudDrive? = nil
    ) {
        self.store = store
        self.mounts = mounts
        self.rclone = rclone
        self.oauth = oauth
        self.dependencies = dependencies
        self.resolverSession = resolverSession
        _state = State(initialValue: state)
        _oauthRunning = State(initialValue: oauthRunning)
        _testState = State(initialValue: testState)
        _errorMessage = State(initialValue: errorMessage)
        _saved = State(initialValue: saved)
        _working = State(initialValue: working)
        _cancelled = State(initialValue: cancelled)
        _finishing = State(initialValue: finishing)
        self.pickKeyFile = pickKeyFile ?? Self.runKeyFilePanel
        self.pickMountDirectory = pickMountDirectory ?? Self.runMountDirectoryPanel
        self.editingTarget = editingTarget
        // Edit mode: pre-fill the state AT INIT (the scene re-creates this
        // view when the AppModel's editing target changes, so a fresh
        // target re-seeds; no onAppear needed - an onAppear modifier on
        // the body broke the appearance-modifier discovery the tests use).
        if let editingTarget, state.editSeedDriveID == nil {
            var seeded = state
            Self.seedForEditing(&seeded, from: editingTarget)
            _state = State(initialValue: seeded)
        }
    }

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
                .disabled(working)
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
            if state.reuseMissingSection { return false }
            if state.provider.authKind == .oauth {
                return (state.reusedRemoteName != nil || state.oauthToken != nil) && !oauthRunning
            }
            return state.reusedRemoteName != nil || missingRequiredFields.isEmpty
        case .options:
            if mountPathCollisionMessage != nil { return false }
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

    /// The drive whose mount path collides with this wizard's effective
    /// mount path (custom or default), if any. A duplicate path would
    /// make the new drive permanently unmountable - it is blocked here,
    /// before anything is saved.
    private var mountPathCollisionMessage: String? {
        let path = effectiveMountPath
        // Exclude the drive being edited so it doesn't collide with itself.
        guard let conflict = store.conflictingDrive(
            mountPath: path, excluding: state.editSeedDriveID ?? UUID()) else { return nil }
        return "\(conflict.name) already mounts at \(path). Choose a different folder or drive name."
    }

    /// The mount path this wizard run will actually use.
    private var effectiveMountPath: String {
        if state.useCustomMountPath, !state.customMountPath.trimmingCharacters(in: .whitespaces).isEmpty {
            return state.customMountPath.trimmingCharacters(in: .whitespaces)
        }
        return "/Volumes/\(store.uniqueVolumeName(base: effectiveVolumeName))"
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
                if let finishing {
                    // D4: the post-browser work (remote creation, account
                    // identification) is silent otherwise; the user sees a
                    // green "Signed in" with Continue disabled for seconds.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(finishing).font(.callout).foregroundColor(.secondary)
                    }
                } else if state.isReusingAccount {
                    if state.reuseMissingSection {
                        Label("This account's connection is missing from rclone.conf (the config may have been reset or restored). Sign in again to recreate it - then pick the account.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label(reuseConfirmationText, systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.callout)
                    }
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
                    PickerOption(title: newAccountTitle, value: "")
                    ForEach(accounts) { account in
                        PickerOption(title: accountPickerTitle(account), value: account.remoteName)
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
                state.reuseMissingSection = false
                if selection.isEmpty {
                    state.reusedRemoteName = nil
                    state.accountLabel = nil
                } else {
                    state.reusedRemoteName = selection
                    let account = store.existingAccounts(for: state.provider)
                        .first { $0.remoteName == selection }
                    state.accountLabel = account?.label
                    // The picker's account list comes from config.json;
                    // the rclone section can be missing after a wipe or
                    // partial restore. Verify before trusting the reuse.
                    let name = selection
                    Task { @MainActor in
                        state.reuseMissingSection = !(await rclone.remoteExists(name: name))
                    }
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
                        PickerOption(title: "AWS S3", value: true)
                        PickerOption(title: "S3-compatible (Wasabi, MinIO, ...)", value: false)
                    }
                    .pickerStyle(.menu)
                    .frame(width: 280)
                }
                .padding(.bottom, 4)
            }

            ForEach(state.provider.fields) { field in
                CredentialFieldRow(field: field, value: binding(field.key)) {
                    chooseKeyFile(for: field)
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
        if let url = pickKeyFile() {
            state.credentials[field.key] = url.path
            invalidateInputs()
        }
    }

    /// Test accessor for the wizard's current state.
    var stateForTesting: WizardState { state }

    /// Edit mode: pre-fills a wizard state from the drive being edited
    /// (pure; the init applies it, tests verify it directly).
    static func seedForEditing(_ state: inout WizardState, from drive: CloudDrive) {
        state.editSeedDriveID = drive.id
        state.provider = drive.provider
        state.volumeName = drive.name
        state.remotePath = drive.remotePath ?? ""
        state.useCustomMountPath = !drive.mountPath.hasPrefix("/Volumes/")
        state.customMountPath = drive.mountPath
        state.readOnly = drive.readOnly
        state.mountAtLogin = drive.mountAtLogin
        state.backend = drive.backend
        state.vfs = drive.vfs
        state.cryptEnabled = drive.crypt != nil
        if let crypt = drive.crypt {
            state.cryptFilenameEncryption = crypt.filenameEncryption
            state.cryptDirectoryNames = crypt.directoryNameEncryption
            state.cryptUseSalt = crypt.usesFilenameSalt
        }
        state.reusedRemoteName = drive.remoteName
        state.step = .options
    }

    /// Fills the custom mount path from the native directory picker:
    /// the chosen folder is the PARENT, the drive name (slugged to a
    /// Finder-safe last component) becomes the mount folder.
    func chooseMountDirectory() {
        guard let parent = pickMountDirectory() else { return }
        let slug = effectiveVolumeName
            .replacingOccurrences(of: "/", with: "-")
        state.customMountPath = parent
            .appendingPathComponent(slug)
            .path
    }

    /// The real file picker, isolated from the flow above so tests can
    /// stub it out (runModal cannot run in a headless probe process).
    static func runKeyFilePanel() -> URL? {
        let panel = keyFilePanel()
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// The real directory picker for the custom mount path. Isolated
    /// so tests can stub it (runModal cannot run in a headless probe
    /// process). Picks the PARENT folder; the mount point is that folder
    /// plus the drive name (the field stays editable - the app creates
    /// the final directory at mount time).
    static func runMountDirectoryPanel() -> URL? {
        let panel = mountDirectoryPanel()
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Panel construction is headless-testable; only runModal blocks.
    static func mountDirectoryPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        return panel
    }

    /// Panel construction is headless-testable; only runModal blocks.
    static func keyFilePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        return panel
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
                    finishing = "Looking up your OneDrive drive ..."
                    guard let accessToken = AccountIdentityResolver.parseAccessToken(from: token),
                          let drive = await AccountIdentityResolver.oneDriveDefaultDrive(accessToken: accessToken, session: resolverSession) else {
                        state.oauthToken = nil
                        throw WizardError.oneDriveDiscovery
                    }
                    state.oneDriveDrive = drive
                }

                // Create the remote immediately so the account can be
                // identified right after sign-in - the user must see
                // which account the browser actually picked.
                finishing = "Saving the sign-in ..."
                let remoteName = try await ensureRemoteCreated()
                // A cancel DURING the creation (the onDisappear cleanup
                // already ran with a nil name) must not leave the freshly
                // created section as an orphan holding a live token.
                if cancelled {
                    try? await rclone.configDelete(name: remoteName)
                    return
                }

                finishing = "Identifying the account ..."
                state.accountLabel = await AccountIdentityResolver.resolve(
                    provider: state.provider,
                    remoteName: remoteName,
                    tokenJSON: token,
                    rclone: rclone,
                    session: resolverSession
                )
            } catch OAuthError.cancelled {
                // Intentional cancel (Cancel sign-in button, provider
                // switch): not an error, never an alert.
            } catch {
                errorMessage = error.localizedDescription
            }
            oauthRunning = false
            finishing = nil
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
                }
                LabeledRow("Custom mount path", footnote: customPathFootnote) {
                    HStack {
                        Toggle("", isOn: $state.useCustomMountPath)
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                        TextField("/Users/you/mounts/drive", text: $state.customMountPath)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                            .disabled(!state.useCustomMountPath)
                        Button("Choose...") {
                            chooseMountDirectory()
                        }
                        .disabled(!state.useCustomMountPath)
                    }
                }
                if let collision = mountPathCollisionMessage {
                    Label(collision, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                LabeledRow("Mount engine", footnote: state.backend.explanation) {
                    Picker("", selection: $state.backend) {
                        ForEach(MountBackend.allCases) { backend in
                            PickerOption(title: backend.displayName, value: backend)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 200)
                }
                Toggle("Read-only mount", isOn: $state.readOnly)
                Toggle("Mount automatically when \(Brand.appName) starts", isOn: $state.mountAtLogin)

                Divider()

                LabeledRow("Streaming preset (VFS cache)", footnote: selectedModeExplanation) {
                    Picker("", selection: $state.vfs.cacheMode) {
                        ForEach(VFSMode.allCases) { mode in
                            PickerOption(title: mode.displayName, value: mode)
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
                            get: { state.vfs.readAheadMB ?? 0 },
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

    private var customPathFootnote: String {
        "Leave off to mount under /Volumes (first mount asks for your Mac password once)."
    }

    private var mountPathPreview: String {
        effectiveMountPath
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
                                        PickerOption(title: mode.displayName, value: mode)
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
                    case .notRun, .failed: EmptyView()
                    case .running: ProgressView().controlSize(.small)
                    case .passed:
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                    Spacer()
                }

                if case .failed(let message) = testState {
                    ViewThatFits(in: .vertical) {
                        connectionError(message)
                        ScrollView {
                            connectionError(message)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxHeight: 96, alignment: .topLeading)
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

    private func connectionError(_ message: String) -> some View {
        Label(message, systemImage: "xmark.circle.fill")
            .foregroundColor(.red)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    // MARK: Actions

    private func runTest() async {
        guard !working, !cancelled else { return }
        testState = .running
        working = true
        defer {
            working = false
            if cancelled { Task { await cleanupOnCancel() } }
        }
        do {
            let remoteName = try await ensureRemoteCreated()
            guard !cancelled else { return }
            // D9: with encryption enabled, test through the overlay the
            // drive will actually mount - a wrong password shows up
            // here instead of as a broken drive after save.
            let testRemote: String
            if state.cryptEnabled {
                let overlay = try await ensureCryptOverlayCreated(baseRemoteName: remoteName)
                testRemote = overlay + ":"
            } else {
                testRemote = remoteName + ":" + (sanitizedWizardRemotePath ?? "")
            }
            guard !cancelled else { return }
            try await rclone.testConnection(remote: testRemote)
            testState = .passed
        } catch {
            testState = .failed(cleanError(error))
        }
    }

    /// Creates (idempotently by NAME, always fresh by CONTENT) the crypt
    /// overlay section for this wizard run, used by BOTH Test Connection
    /// and save() so the test exercises exactly what will be mounted
    /// (D9). The name is allocated once and kept stable (the drive
    /// stores it; cancel-cleanup needs it), but the section is REBUILT
    /// from live wizard state on every call - a password or folder
    /// change after a Test Connection must not leave the drive mounting
    /// the OLD overlay. The subfolder lives inside the overlay: the
    /// crypt section wraps base:subpath, the drive mounts the overlay
    /// itself.
    private func ensureCryptOverlayCreated(baseRemoteName: String) async throws -> String {
        let overlayName = state.createdCryptRemoteName ?? store.uniqueCryptRemoteName(remoteName: baseRemoteName)
        let basePath = baseRemoteName + ":" + (sanitizedWizardRemotePath ?? "")
        var cryptParameters: [String: String] = [
            "remote": basePath,
            "filename_encryption": state.cryptFilenameEncryption.rawValue,
            "directory_name_encryption": state.cryptDirectoryNames ? "true" : "false",
        ]
        cryptParameters["password"] = try await rclone.obscure(state.cryptPassword)
        if state.cryptUseSalt, !state.cryptSalt.isEmpty {
            cryptParameters["password2"] = try await rclone.obscure(state.cryptSalt)
        }
        // Always delete-then-create: the section may exist from an
        // earlier Test Connection with STALE parameters (reviewer
        // finding: password/folder changes after a test must not leave
        // the saved drive mounting the old overlay).
        if await rclone.remoteExists(name: overlayName) {
            try await rclone.configDelete(name: overlayName)
        }
        try await rclone.configCreate(
            name: overlayName,
            type: "crypt",
            parameters: cryptParameters,
            obscure: true
        )
        state.createdCryptRemoteName = overlayName
        return overlayName
    }

    private func save() async {
        working = true
        defer { working = false }
        do {
            let remoteName = try await ensureRemoteCreated()
            let cryptSectionName = state.cryptEnabled ? try await ensureCryptOverlayCreated(baseRemoteName: remoteName) : nil
            let crypt = state.cryptEnabled ? CryptSettings(
                filenameEncryption: state.cryptFilenameEncryption,
                directoryNameEncryption: state.cryptDirectoryNames,
                usesFilenameSalt: state.cryptUseSalt && !state.cryptSalt.isEmpty
            ) : nil
            let volumeName = store.uniqueVolumeName(base: effectiveVolumeName)
            let mountPath: String
            if state.useCustomMountPath, !state.customMountPath.trimmingCharacters(in: .whitespaces).isEmpty {
                mountPath = state.customMountPath.trimmingCharacters(in: .whitespaces)
            } else {
                mountPath = "/Volumes/\(volumeName)"
            }
            // Edit mode: the target drive's id is preserved (upsert
            // replaces it); create mode excludes nothing.
            let editingID = state.editSeedDriveID
            // Defensive re-check (the options step already blocks this;
            // external state could have changed since).
            if let conflict = store.conflictingDrive(mountPath: mountPath, excluding: editingID ?? UUID()) {
                throw WizardError.validation("\(conflict.name) already mounts at \(mountPath). Choose a different folder or drive name.")
            }

            var drive = CloudDrive(name: volumeName, remoteName: remoteName, provider: state.provider, mountPath: mountPath)
            if let editingID {
                drive.id = editingID
            }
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
            if let editingID, mounts.phase(for: editingID) == .mounted {
                // Applied live: remount so the new settings take effect.
                let savedDrive = drive
                Task {
                    await mounts.unmount(savedDrive, preserveMountPoint: true)
                    await mounts.mount(savedDrive)
                }
            } else if state.mountNow {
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
        if let reused = state.reusedRemoteName {
            // The reuse path never creates sections: if the picked
            // account's section is gone, refuse (the account step
            // already warns; this is the save/test-time hard guard).
            guard await rclone.remoteExists(name: reused) else {
                throw WizardError.missingRemoteSection(name: reused)
            }
            return reused
        }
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

// MARK: - Probe-named wizard rows

/// One labeled credential form row. Named as its own struct so the probe
/// harness can invoke the form's ForEach content closure with an exact
/// type (mirror descent does not call content closures; see ViewProbe).
struct CredentialFieldRow: View {
    let field: ProviderField
    let value: Binding<String>
    let chooseKeyFile: () -> Void

    var body: some View {
        LabeledRow(field.title) {
            switch field.kind {
            case .text:
                TextField(field.placeholder, text: value)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
            case .secret:
                SecureField(field.placeholder, text: value)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
            case .number:
                TextField(field.placeholder, text: value)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
            case .path:
                HStack {
                    TextField(field.placeholder, text: value)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                    Button("Browse") { chooseKeyFile() }
                }
            }
        }
    }
}

/// Tagged menu option for the wizard's pickers. Named as its own struct
/// for the same probe reason as CredentialFieldRow: inline
/// Text(...).tag(...) rows materialize as private SwiftUI wrapper types
/// no test module can spell.
struct PickerOption<Kind: Hashable>: View {
    let title: String
    let value: Kind

    var body: some View {
        Text(title).tag(value)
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
                Text("Opens your browser for the official sign-in flow. \(Brand.appName) never sees your password; it only stores the resulting access token in your local rclone config (mode 600).")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}
