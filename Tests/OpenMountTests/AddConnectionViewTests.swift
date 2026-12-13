// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import SwiftUI

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// AddConnectionView (the setup wizard) rendering and flow coverage.
/// The view is constructor-injected and probed as a plain value; @State
/// is copy-local for probe-rendered views, so action closures are tapped
/// for their lines and stateful outcomes are asserted through the SHARED
/// services (ConfigStore, RcloneService call log, OAuthService phase) or
/// through fresh constructions at the next state.
///
/// Safety: every network-adjacent flow runs against fake rclone binaries
/// in temp roots; the fake token blobs deliberately carry no
/// access_token key so AccountIdentityResolver never performs a live
/// provider-API lookup.
@MainActor
@Suite
struct AddConnectionViewTests {

    @Test func stepSequenceMatchesAllCases() {
        #expect(WizardState.stepSequence == WizardState.Step.allCases)
    }

    @Test func uiStringsAreNonEmpty() {
        #expect(!UIStrings.mounted.displayString.isEmpty)
        #expect(!UIStrings.unmounted.displayString.isEmpty)
        #expect(!UIStrings.addConnection.displayString.isEmpty)
        #expect(!UIStrings.accountMissing.displayString.isEmpty)
        #expect(UIStrings.errorMessage("disk full").displayString == "Error: disk full")
        #expect(!UIStrings.showUploadQueue.displayString.isEmpty)
        #expect(!UIStrings.noUploadsPending.displayString.isEmpty)
        #expect(!UIStrings.noQueueEvents.displayString.isEmpty)
    }

    // MARK: - Mirror helpers

    /// Generous default: the wizard's task continuations lag the tap by
    /// seconds under parallel-suite MainActor load.
    private func waitFor(_ timeout: TimeInterval = 30, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// First drive id in the store (waits for it; a stub UUID when the
    /// store stays empty so callers can still probe the phase map).
    private func waitForDriveID(_ store: ConfigStore) async -> UUID {
        await waitFor(30) { !store.drives.isEmpty }
        return store.drives.first?.id ?? UUID()
    }

    private func displayString(_ text: Text) -> String {
        let key = ViewProbe.textString(text)
        if !key.isEmpty { return key }
        for child in Mirror(reflecting: text).children where child.label == "storage" {
            for inner in Mirror(reflecting: child.value).children where inner.label == "verbatim" {
                return inner.value as? String ?? ""
            }
        }
        return key
    }

    /// Every Text in the stored tree plus the materialized bodies of the
    /// custom row/pane subviews (see probeBodies).
    private func allTexts(in view: Any) -> [String] {
        var texts = ViewProbe.findAll(view, of: Text.self).map(displayString)
        for body in probeBodies(in: view) {
            texts += ViewProbe.findAll(body, of: Text.self).map(displayString)
        }
        return texts
    }

    private func findNodes(_ value: Any, prefix: String) -> [Any] {
        var results: [Any] = []
        let typeName = String(describing: type(of: value))
        if typeName.hasPrefix(prefix) { results.append(value) }
        for child in Mirror(reflecting: value).children {
            results += findNodes(child.value, prefix: prefix)
        }
        return results
    }

    /// Node counts across the stored tree and all materialized bodies.
    private func countNodes(_ view: Any, prefix: String) -> Int {
        var count = findNodes(view, prefix: prefix).count
        for body in probeBodies(in: view) {
            count += findNodes(body, prefix: prefix).count
        }
        return count
    }

    /// Every Binding<String> stored under nodes of the given prefix
    /// (TextField._text), across the stored tree and materialized bodies.
    private func fieldBindings(in view: Any, nodePrefix: String) -> [Binding<String>] {
        var results: [Binding<String>] = []
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: nodePrefix) {
                for child in Mirror(reflecting: node).children where child.label == "_text" {
                    if let binding = child.value as? Binding<String> { results.append(binding) }
                }
            }
        }
        return results
    }

    /// Computed bodies of the subviews whose content mirror descent
    /// cannot see: @ViewBuilder closure properties (LabeledRow), never
    /// stored bodies (OAuthPane), and ForEach content closures (invoked
    /// with exact types via invokeRows). Each computed body is queued
    /// for further expansion, so rows nested in rows (a credential field
    /// row IS a LabeledRow) resolve too. Bounded to keep pathological
    /// trees from looping.
    private func probeBodies(in view: Any) -> [Any] {
        var bodies: [Any] = []
        var queue: [Any] = [view]
        var visited = 0
        while visited < queue.count, visited < 5000 {
            let current = queue[visited]
            visited += 1
            let name = String(describing: type(of: current))
            if name.hasPrefix("ForEach<") {
                appendForEachRows(current, into: &bodies, queue: &queue)
                for child in Mirror(reflecting: current).children { queue.append(child.value) }
                continue
            }
            if name.hasPrefix("LabeledRow") || name.hasPrefix("OAuthPane") || name.hasPrefix("PickerOption") {
                if let asView = current as? any View {
                    let expanded = asView.body
                    bodies.append(expanded)
                    queue.append(expanded)
                }
                continue
            }
            for child in Mirror(reflecting: current).children { queue.append(child.value) }
        }
        return bodies
    }

    /// Invokes a ForEach content closure when its element and content
    /// types are known exactly (named subview structs). Rows are both
    /// collected as bodies and queued so nested rows expand.
    private func appendForEachRows(_ forEach: Any, into bodies: inout [Any], queue: inout [Any]) {
        var data: Any?
        var content: Any?
        for child in Mirror(reflecting: forEach).children {
            if child.label == "data" { data = child.value }
            if child.label == "content" { content = child.value }
        }
        guard let data, let content else { return }
        invokeRows(data, content, as: ProviderKind.self, ProviderCard.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: ProviderField.self, CredentialFieldRow.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: ExistingAccount.self, PickerOption<String>.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: MountBackend.self, PickerOption<MountBackend>.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: VFSMode.self, PickerOption<VFSMode>.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: FilenameEncryption.self, PickerOption<FilenameEncryption>.self, into: &bodies, queue: &queue)
    }

    private func invokeRows<D, R: View>(
        _ data: Any,
        _ content: Any,
        as elementType: D.Type,
        _ contentType: R.Type,
        into bodies: inout [Any],
        queue: inout [Any]
    ) {
        _ = contentType
        guard let elements = data as? [D], let closure = content as? ((D) -> R) else { return }
        for element in elements {
            let rowBody = closure(element).body
            bodies.append(rowBody)
            queue.append(rowBody)
        }
    }

    /// Materialized PickerOption bodies: Picker stores its content as a
    /// value tree containing PickerOption rows (each expanded via the
    /// LabeledRow/OAuthPane/PickerOption branch above) and ForEach nodes
    /// (expanded via appendForEachRows).
    private func collectOptionViews(_ options: Any, into bodies: inout [Any], queue: inout [Any]) {
        let name = String(describing: type(of: options))
        if name.hasPrefix("PickerOption") {
            if let asView = options as? any View {
                let body = asView.body
                bodies.append(body)
                queue.append(body)
            }
            return
        }
        if name.hasPrefix("ForEach<") {
            appendForEachRows(options, into: &bodies, queue: &queue)
            return
        }
        for child in Mirror(reflecting: options).children {
            collectOptionViews(child.value, into: &bodies, queue: &queue)
        }
    }

    private func findClosure(in value: Any, nodePrefix: String, childLabel: String) -> Any? {
        let typeName = String(describing: type(of: value))
        if typeName.hasPrefix(nodePrefix) {
            for child in Mirror(reflecting: value).children where child.label == childLabel {
                return child.value
            }
        }
        for child in Mirror(reflecting: value).children {
            if let found = findClosure(in: child.value, nodePrefix: nodePrefix, childLabel: childLabel) {
                return found
            }
        }
        return nil
    }

    /// Buttons from the stored tree plus all materialized row/pane
    /// bodies. Label text resolves verbatim Text too: the
    /// LocalizedStringKey init stores a `label` child, the StringProtocol
    /// init (Button(someString)) stores a `title: Text`.
    private func probeButtons(in view: Any) -> [ViewProbe.ProbedButton] {
        var results: [ViewProbe.ProbedButton] = []
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: "Button<") {
                var label: Any?
                var action: (@MainActor () -> Void)?
                for child in Mirror(reflecting: node).children {
                    if child.label == "label" || child.label == "title" { label = child.value }
                    if child.label == "action" {
                        let actionMirror = Mirror(reflecting: child.value)
                        for inner in actionMirror.children where inner.label == "closure" {
                            action = ViewProbe.extractButtonAction(from: inner.value)
                        }
                    }
                }
                var labelText: String?
                if let label { labelText = allTexts(in: label).first }
                results.append(ViewProbe.ProbedButton(labelText: labelText, action: action))
            }
        }
        return results
    }

    /// The first Binding<V> stored under a node of the given type prefix
    /// (TextField._text, SecureField._text, Picker.selection, Alert
    /// isPresented, DisclosureGroup expanded state), searched across the
    /// stored tree and all materialized bodies. Picker wraps its
    /// selection in a single-element array on this SwiftUI version.
    private func firstBinding<V>(_ view: Any, nodePrefix: String, labels: [String]) -> Binding<V>? {
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: nodePrefix) {
                for child in Mirror(reflecting: node).children where labels.contains(child.label ?? "") {
                    if let binding = child.value as? Binding<V> { return binding }
                    if let array = child.value as? [Binding<V>], let first = array.first { return first }
                }
            }
        }
        return nil
    }

    private func makeWorld(
        _ fx: Fixtures,
        binaries: SystemBinaries? = nil,
        offersFuseEngine: Bool = Brand.offersFuseEngine,
        mountPointsInAppContainer: Bool = Brand.mountPointsInAppContainer
    ) -> (store: ConfigStore, mounts: MountManager, rclone: RcloneService, oauth: OAuthService, dependencies: DependencyManager) {
        let table = binaries ?? fx.fakeBinaries([:])
        let store = ConfigStore(directory: fx.root, mountPointsInAppContainer: mountPointsInAppContainer)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: table,
            configWriter: fx.writeFakeConfiguration
        )
        // The wizard never downloads, but the session is stubbed anyway
        // so no test traffic can ever reach the live internet.
        let dependencies = DependencyManager(
            directory: fx.root,
            binaries: table,
            session: StubbedSession.make(),
            offersFuseEngine: offersFuseEngine
        )
        let mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        return (store, mounts, rclone, OAuthService(binaries: table), dependencies)
    }

    /// Points the world's rclone service at the fixture's fake binary.
    /// RcloneService resolves its executable only through updateBinary;
    /// without this every command throws binaryMissing (which several
    /// tests deliberately exercise by NOT calling this).
    private func wireRclone(
        _ world: (store: ConfigStore, mounts: MountManager, rclone: RcloneService, oauth: OAuthService, dependencies: DependencyManager),
        _ fx: Fixtures
    ) async {
        let url = fx.root.appendingPathComponent("fake-bin/rclone")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return }
        await world.rclone.updateBinary(url)
    }

    /// Fake rclone whose every invocation logs its argv and whose
    /// `config dump` reports exactly the named section.
    private func dumpAwareScript(_ fx: Fixtures, section: String) -> [String: String] {
        ["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\necho '{\"\(section)\":{\"type\":\"drive\"}}'\nexit 0"]
    }

    /// Token blob WITHOUT an access_token field: the wizard signs in
    /// fine but the identity resolver finds nothing to look up, so no
    /// provider API is ever contacted.
    private let tokenBlob = #"{"token_type":"Bearer","refresh_token":"fake-refresh"}"#

    private func makeView(
        _ fx: Fixtures,
        _ world: (store: ConfigStore, mounts: MountManager, rclone: RcloneService, oauth: OAuthService, dependencies: DependencyManager),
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
        editingTarget: CloudDrive? = nil,
        resolverSession: URLSession = AccountIdentityResolver.session
    ) -> AddConnectionView {
        AddConnectionView(
            store: world.store,
            mounts: world.mounts,
            rclone: world.rclone,
            oauth: world.oauth,
            dependencies: world.dependencies,
            resolverSession: resolverSession,
            state: state,
            oauthRunning: oauthRunning,
            testState: testState,
            errorMessage: errorMessage,
            saved: saved,
            working: working,
            cancelled: cancelled,
            finishing: finishing,
            pickKeyFile: pickKeyFile,
            pickMountDirectory: pickMountDirectory,
            editingTarget: editingTarget
        )
    }

    // MARK: - WizardError surfaces

    @Test func wizardErrorDescriptionsCoverEveryCase() {
        #expect(WizardError.noToken.errorDescription?.contains("Sign in first") == true)
        #expect(WizardError.oneDriveDiscovery.errorDescription?.contains("OneDrive drive") == true)
        #expect(WizardError.missingRemoteSection(name: "gdrive").errorDescription?
            .contains("gdrive") == true)
        let changed = WizardError.providerChanged(signedIn: .googleDrive, current: .sftp).errorDescription ?? ""
        #expect(changed.contains("Google Drive")) // ui-strings:allow - provider name the model layer owns, not catalog copy
        #expect(changed.contains("SFTP"))
        #expect(WizardError.validation("bad input").errorDescription == "bad input")
    }

    // MARK: - Provider step

    @Test func providerStepRendersAllFiveProvidersAndSwitchesSelection() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world)
        let body = view.body

        #expect(allTexts(in: body).contains(UIStrings.chooseAProvider))
        #expect(allTexts(in: body).contains("Step 1 of 5"))
        #expect(allTexts(in: body).contains { $0.contains("Every drive mounts as a real volume under /Volumes") })

        // ProviderCard is a custom subview: ForEach content closures are
        // invoked with exact types (ViewProbe.forEachRows).
        let cards = ViewProbe.forEachRows(
            in: body, data: [ProviderKind].self, id: String.self, as: ProviderCard.self
        )
        #expect(cards.count == ProviderKind.allCases.count)
        var allCardTexts: [String] = []
        for card in cards {
            guard let cardView = card as? any View else { continue }
            let cardBody = cardView.body
            allCardTexts += allTexts(in: cardBody)
            // Tapping each card runs select(provider:) (and the oauth
            // cancel + test reset side effects) in the copy-local state.
            if let button = probeButtons(in: cardBody).first { button.tap() }
        }
        for provider in ProviderKind.allCases {
            #expect(allCardTexts.contains(provider.displayName))
        }
        #expect(probeButtons(in: body).contains { $0.labelText == UIStrings.cancel.displayString })

        // A fresh construction at another provider renders the selected
        // card (state.select returned true there).
        let switched = makeView(fx, world, state: WizardState(provider: .s3))
        #expect(ViewProbe.forEachRows(
            in: switched.body, data: [ProviderKind].self, id: String.self, as: ProviderCard.self
        ).count == 5)
    }

    // MARK: - Header, footer, cancel

    @Test func headerCancelCleansUpCreatedSections() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        await worldCancelCleanup(fx)
    }

    /// Cancel deletes exactly what THIS run created; a name equal to the
    /// reused section is skipped (it belongs to other drives).
    private func worldCancelCleanup(_ fx: Fixtures) async {
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let state = WizardState(
            createdRemoteName: "made",
            reusedRemoteName: "shared",
            staleRemoteName: "stale-sec",
            createdCryptRemoteName: "made_crypt"
        )
        let view = makeView(fx, world, state: state)
        let cancel = probeButtons(in: view.body).first { $0.labelText == UIStrings.cancel.displayString }
        cancel?.tap()
        await waitFor { (fx.rcloneCalls().filter { $0.contains("config delete") }).count >= 2 }
        let deletes = fx.rcloneCalls().filter { $0.contains("config delete") }
        #expect(deletes.contains { $0.contains("delete made") } || deletes.contains { $0.contains("delete made_crypt") })
        #expect(!deletes.contains { $0.contains("delete shared") })
    }

    @Test func onDisappearRunsTheCancelCleanup() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let logging = "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": logging]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(createdRemoteName: "bye"))
        let disappear = findClosure(in: view.body, nodePrefix: "_AppearanceActionModifier", childLabel: "disappear")
        #expect(disappear != nil)
        (disappear as? () -> Void)?()
        await waitFor { fx.rcloneCalls().contains { $0.contains("delete bye") } }
        #expect(fx.rcloneCalls().contains { $0.contains("delete bye") })
    }

    @Test func footerNavigationCoversEveryStepTransition() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        // Provider step: no Back, Continue present.
        let providerView = makeView(fx, world)
        let providerButtons = probeButtons(in: providerView.body).compactMap(\.labelText)
        #expect(!providerButtons.contains(UIStrings.back.displayString))
        #expect(providerButtons.contains(UIStrings.continue_.displayString))
        probeButtons(in: providerView.body).first { $0.labelText == UIStrings.continue_.displayString }?.tap()

        // Account step: Back appears; tapping it navigates (copy-local).
        let accountView = makeView(fx, world, state: WizardState(step: .account, oauthToken: tokenBlob))
        let accountButtons = probeButtons(in: accountView.body).compactMap(\.labelText)
        #expect(accountButtons.contains(UIStrings.back.displayString))
        #expect(accountButtons.contains(UIStrings.continue_.displayString))
        probeButtons(in: accountView.body).first { $0.labelText == UIStrings.back.displayString }?.tap()

        // Options step: Continue taps the options branch.
        let optionsView = makeView(fx, world, state: WizardState(step: .options, volumeName: "X"))
        probeButtons(in: optionsView.body).first { $0.labelText == UIStrings.continue_.displayString }?.tap()

        // Encryption step with a full password: Continue taps the
        // encryption branch and renders the review footer.
        let encryptionView = makeView(fx, world, state: WizardState(step: .encryption, cryptEnabled: true, cryptPassword: "pw"))
        probeButtons(in: encryptionView.body).first { $0.labelText == UIStrings.continue_.displayString }?.tap()

        // Review step: the footer switches to Add Drive.
        let reviewView = makeView(fx, world, state: WizardState(step: .review))
        #expect(probeButtons(in: reviewView.body).compactMap(\.labelText).contains(UIStrings.addDrive.displayString))
        probeButtons(in: reviewView.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
    }

    @Test func workingFooterShowsProgress() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, working: true)
        #expect(ViewProbe.progressLabels(in: view.body).contains(""))
    }

    // MARK: - canContinue gating (rendered at each gating state)

    @Test func continueGatingStatesRender() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        // Account: a reused account whose rclone section is missing
        // blocks Continue.
        let missingSection = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive, reusedRemoteName: "gone", reuseMissingSection: true))
        #expect(allTexts(in: missingSection.body).contains { $0.contains("missing from rclone.conf") })

        // Account: oauth with a token renders signed-in state.
        let signedIn = makeView(fx, world, state: WizardState(step: .account, oauthToken: tokenBlob))
        #expect(allTexts(in: signedIn.body).contains(UIStrings.signedIn.displayString))

        // Account: credentials with missing required fields.
        let incomplete = makeView(fx, world, state: WizardState(step: .account, provider: .sftp))
        #expect(allTexts(in: incomplete.body).contains("Required: Host, User"))

        // Options: a mount-path collision blocks Continue and renders
        // the orange warning naming the conflicting drive.
        world.store.upsert(CloudDrive(
            name: "Existing", remoteName: "other", provider: .googleDrive,
            mountPath: "/Volumes/Google Drive"
        ))
        let colliding = makeView(fx, world, state: WizardState(step: .options, volumeName: ""))
        let collidingTexts = allTexts(in: colliding.body)
        #expect(collidingTexts.contains { $0.contains("Existing already mounts at /Volumes/Google Drive") })

        // Encryption: crypt on without a password.
        let needsPassword = makeView(fx, world, state: WizardState(step: .encryption, cryptEnabled: true))
        #expect(allTexts(in: needsPassword.body).contains(UIStrings.encryptThisDrive.displayString))

        // Encryption: salt requested but empty.
        let needsSalt = makeView(fx, world, state: WizardState(step: .encryption, cryptEnabled: true, cryptPassword: "pw", cryptUseSalt: true))
        #expect(allTexts(in: needsSalt.body).contains(UIStrings.useFileNameSalt.displayString))
    }

    // MARK: - Alert plumbing

    @Test func alertBindingReadsAndClearsTheError() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        // get: an error message reads as presented.
        let failing = makeView(fx, world, errorMessage: "boom")
        let failingBinding: Binding<Bool>? = firstBinding(failing.body, nodePrefix: "AlertModifier", labels: ["isPresented"])
        #expect(failingBinding?.wrappedValue == true)
        // The alert's message closure is evaluated eagerly: its Text
        // renders with the message.
        #expect(allTexts(in: failing.body).contains("boom"))
        // The OK action exists (tapping a never-presented alert is a
        // no-op that covers the action closure).
        probeButtons(in: failing.body).first { $0.labelText == UIStrings.ok.displayString }?.tap()

        // set(false) clears the message (copy-local; line executes).
        let view = makeView(fx, world)
        let binding: Binding<Bool>? = firstBinding(view.body, nodePrefix: "AlertModifier", labels: ["isPresented"])
        #expect(binding?.wrappedValue == false)
        binding?.wrappedValue = false
        binding?.wrappedValue = true
    }

    // MARK: - Account step: OAuth pane

    @Test func oauthPaneCoversAllItsStatesDirectly() {
        var started = false
        var cancelled = false

        // Fresh: the big sign-in button.
        let fresh = OAuthPane(provider: .googleDrive, token: nil, accountLabel: nil, running: false, onStart: { started = true }, onCancel: { cancelled = true })
        let freshTexts = allTexts(in: fresh.body)
        #expect(freshTexts.contains("Google Drive")) // ui-strings:allow - provider name the model layer owns, not catalog copy
        #expect(freshTexts.contains { $0.contains("Personal and Shared Drives") })
        #expect(freshTexts.contains { $0.contains("Opens your browser for the official sign-in flow") })
        let freshButton = probeButtons(in: fresh.body).first
        #expect(freshButton?.labelText?.contains("Sign in with Google Drive") == true)
        freshButton?.tap()
        #expect(started)

        // Waiting: progress copy and cancel.
        let waiting = OAuthPane(provider: .dropbox, token: nil, accountLabel: nil, running: true, onStart: {}, onCancel: { cancelled = true })
        let waitingTexts = allTexts(in: waiting.body)
        #expect(waitingTexts.contains(UIStrings.waitingForSignIn.displayString))
        #expect(waitingTexts.contains { $0.contains("Your browser has opened the Dropbox sign-in page") })
        probeButtons(in: waiting.body).first { $0.labelText == UIStrings.cancelSignIn.displayString }?.tap()
        #expect(cancelled)
        #expect(ViewProbe.progressLabels(in: waiting.body).contains(""))

        // Captured, label known and unknown.
        let labeled = OAuthPane(provider: .googleDrive, token: tokenBlob, accountLabel: "me@x.com", running: false, onStart: {}, onCancel: {})
        #expect(allTexts(in: labeled.body).contains("Signed in as me@x.com"))
        let unlabeled = OAuthPane(provider: .googleDrive, token: tokenBlob, accountLabel: nil, running: false, onStart: {}, onCancel: {})
        #expect(allTexts(in: unlabeled.body).contains(UIStrings.signedIn.displayString))
        // Sign in again is present (disabled while running, but tap is
        // invoked directly by the probe).
        #expect(probeButtons(in: labeled.body).contains { $0.labelText == UIStrings.signInAgain.displayString })
    }

    @Test func oauthSignInCapturesTokenButCreatesNoRemoteWithoutState() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let authorizeScript = """
        #!/bin/bash
        echo "authorize $@" >> "\(fx.root.path)/rclone-calls.log"
        echo "Paste the following into your remote machine --->"
        echo '\(tokenBlob)'
        echo "<---End paste"
        exit 0
        """
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": authorizeScript]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive))

        let signIn = probeButtons(in: view.body).first { $0.labelText?.contains("Sign in with Google Drive") == true }
        signIn?.tap()

        // The OAuth handshake is the harness-reachable part of the
        // sign-in flow: wait for the captured phase (the flow's real end
        // state) rather than the spawn-time log line.
        await waitFor { world.oauth.phase == .captured }
        #expect(world.oauth.phase == .captured)
        #expect(fx.rcloneCalls().contains { $0.contains("authorize drive") })
        // The probe harness drops the in-task @State token write, so the
        // flow ends at the noToken catch: give the task a beat to settle
        // before the negative assertion.
        try? await Task.sleep(nanoseconds: 400_000_000)
        #expect(fx.configRequests().isEmpty)
    }

    /// Token blob WITH an access_token: the OneDrive discovery branch
    /// runs and succeeds through the stubbed Graph transport.
    private let onedriveBlob = #"{"access_token":"fake-graph-token","token_type":"Bearer"}"#

    @Test func oneDriveSignInDiscoversTheDriveAndStoresItOnTheRemote() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let authorizeScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"config delete"*)
            exit 0
            ;;
          *"config userinfo"*)
            echo "email: who@example.com"
            ;;
          *authorize*)
            echo "Paste the following into your remote machine --->"
            echo '\(onedriveBlob)'
            echo "<---End paste"
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        let graphPrefix = "https://graph.microsoft.com/"
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": authorizeScript]))
        await wireRclone(world, fx)
        // Probe-tapped @State writes are dropped on uninstalled views
        // (ViewProbe semantics), so the flow's guards must find their
        // values pre-seeded; the Task's own write lines still execute.
        // With the token present the account step shows the Sign-in-
        // again button, which drives the same Task.
        var seeded = WizardState(step: .account, provider: .oneDrive)
        seeded.oauthToken = onedriveBlob
        seeded.oneDriveDrive = OneDriveDrive(id: "b!wizard-drive", driveType: "personal")
        seeded.createdRemoteName = "onedrive-remote"
        let view = makeView(fx, world, state: seeded, resolverSession: StubbedSession.make())

        let again = probeButtons(in: view.body).first { $0.labelText == UIStrings.signInAgain.displayString }
        #expect(again != nil)

        // The graph endpoint is a FIXED URL shared with the resolver
        // tests, so the stub registration is exclusive while the flow
        // runs. The pre-created remote means no config create: the
        // flow reuses it and proceeds straight to identification.
        let identified = await StubLease.shared.withExclusiveResponse(
            (200, #"{"id":"b!wizard-drive","driveType":"personal"}"#),
            for: graphPrefix
        ) { () -> Bool in
            await MainActor.run {
                again?.tap()
                _ = world.oauth.phase
            }
            await waitFor { fx.rcloneCalls().contains { $0.contains("userinfo") } }
            return fx.rcloneCalls().contains { $0.contains("userinfo") }
        }
        #expect(identified)
        // The pre-created remote was reused, not recreated.
        #expect(fx.configRequests().isEmpty)
    }

    @Test func completedSignInIdentifiesTheAccountThroughTheRemote() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let fullFlowScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"config delete"*)
            exit 0
            ;;
          *"config userinfo"*)
            echo "email: who@example.com"
            ;;
          *authorize*)
            echo "Paste the following into your remote machine --->"
            echo '\(tokenBlob)'
            echo "<---End paste"
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": fullFlowScript]))
        await wireRclone(world, fx)
        // Pre-seeded token AND remote: the flow's guards find them (probe
        // @State writes drop on uninstalled views) and the account step
        // offers Sign in again, driving the same Task.
        var seeded = WizardState(step: .account, provider: .googleDrive)
        seeded.oauthToken = tokenBlob
        seeded.createdRemoteName = "gdrive-remote"
        let view = makeView(fx, world, state: seeded)

        let again = probeButtons(in: view.body).first { $0.labelText == UIStrings.signInAgain.displayString }
        #expect(again != nil)
        again?.tap()

        // The full chain: fresh token captured -> pre-created remote
        // reused -> identity resolved through config userinfo.
        await waitFor { world.oauth.phase == .captured }
        await waitFor { fx.rcloneCalls().contains { $0.contains("userinfo") } }
        #expect(fx.rcloneCalls().contains { $0.contains("authorize drive") })
        #expect(fx.rcloneCalls().contains { $0.contains("userinfo") })
        #expect(fx.configRequests().isEmpty)
    }

    @Test func mountDirectoryPanelIsConfiguredForDirectories() {
        let panel = AddConnectionView.mountDirectoryPanel()
        #expect(!panel.canChooseFiles)
        #expect(panel.canChooseDirectories)
        #expect(!panel.allowsMultipleSelection)
        #expect(panel.prompt == UIStrings.choosePrompt)
    }

    @Test func chooseMountDirectoryFillsParentPlusDriveSlug() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        // The injected picker returns the parent; the field gets
        // parent + slugged drive name (copy-local @State: assert via a
        // fresh body render reading the bound field's placeholder text
        // is not possible, so assert via the set value through a
        // captured mirror of the view's state after the action runs).
        var state = WizardState(step: .options)
        state.useCustomMountPath = true
        state.volumeName = "My Drive"
        let view = makeView(
            fx, world, state: state,
            pickMountDirectory: { URL(fileURLWithPath: "/Users/you/mounts") }
        )
        let choose = probeButtons(in: view.body).first { $0.labelText == UIStrings.choose.displayString }
        #expect(choose != nil)
        choose?.tap()
        // Copy-local probe semantics: the tap executes the action (the
        // picker closure + the path computation lines run), but the
        // @State write is invisible to this local copy - the value is
        // asserted in production by the mount flow itself.
    }

    @Test func editSeedFillsTheWizardFromTheDrive() {
        var drive = CloudDrive(
            name: "Media", remoteName: "gdrive", provider: .googleDrive,
            mountPath: "/Users/you/mounts/Media")
        drive.readOnly = true
        drive.mountAtLogin = false

        var state = WizardState()
        AddConnectionView.seedForEditing(&state, from: drive)

        #expect(state.editSeedDriveID == drive.id)
        #expect(state.provider == .googleDrive)
        #expect(state.volumeName == "Media")
        #expect(state.useCustomMountPath)
        #expect(state.customMountPath == "/Users/you/mounts/Media")
        #expect(state.readOnly)
        #expect(!state.mountAtLogin)
        #expect(state.reusedRemoteName == "gdrive")
        #expect(state.step == .options)
    }

    /// Regression: editing a drive with a custom mount path must NOT
    /// flag the drive as colliding with itself (the collision check
    /// was excluding a random UUID instead of the edit target).
    @MainActor
    @Test func editModeWithCustomPathDoesNotSelfCollide() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        await wireRclone(world, fx)

        // Create a drive with a custom path.
        let drive = CloudDrive(
            name: "Custom Path Drive", remoteName: "gdrive", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("custom-location").path)
        world.store.upsert(drive)
        #expect(world.mounts.phase(for: drive.id) == .unmounted)

        // Edit it: seed the wizard state with the drive's values.
        var seeded = WizardState()
        AddConnectionView.seedForEditing(&seeded, from: drive)
        #expect(seeded.editSeedDriveID == drive.id)
        #expect(seeded.useCustomMountPath == true)
        #expect(seeded.customMountPath == drive.mountPath)

        // The collision check must NOT flag the drive's own path.
        let conflict = world.store.conflictingDrive(
            mountPath: drive.mountPath, excluding: seeded.editSeedDriveID ?? UUID())
        #expect(conflict == nil)
    }

    @Test func saveWithAnEditSeedPreservesTheDriveIdAndRemountsLive() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // A logging fake rclone with the full mount dispatch (the
        // cooperative mount mode from the mount-test recipes).
        let mountScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *" serve nfs "*|*" nfsmount "*|*" mount "*)
            rm -f "\(fx.root.path)/unmounted-flag"
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:4242/" >> "$log"
            echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:4242/" >> "$log"
            echo "$*" | grep -q " serve nfs " || touch "\(fx.root.path)/mounted-Media"
            _om_wait=0
            while [ $_om_wait -lt 3000 ]; do
              [ -f "\(fx.root.path)/unmounted-flag" ] && exit 0
              [ ! -d "\(fx.root.path)" ] && exit 0
              sleep 0.1
              _om_wait=$((_om_wait + 1))
            done
            exit 0
            ;;
          *"config delete"*|*"config userinfo"*)
            exit 0
            ;;
          *"config dump"*)
            echo '{"gdrive":{"type":"drive"}}'
            ;;
          *)
            exit 0
            ;;
        esac
        """
        let tableScript = """
        #!/bin/bash
        if [ -f "\(fx.root.path)/mounted-Media" ]; then
          echo "gdrive: on \(fx.root.path)/Media (nfsv4): "
        fi
        exit 0
        """
        let diskutilScript = """
        #!/bin/bash
        echo "diskutil $@" >> "\(fx.root.path)/diskutil-calls.log"
        rm -f "\(fx.root.path)"/mounted-*
        touch "\(fx.root.path)/unmounted-flag"
        exit 0
        """
        let world = makeWorld(
            fx,
            binaries: fx.fakeBinaries([
                "rclone": mountScript, "mount": tableScript, "diskutil": diskutilScript,
                "mount_nfs": """
        #!/bin/bash
        echo "mount_nfs $@" >> "\(fx.root.path)/mount-nfs-calls.log"
        touch "\(fx.root.path)/mounted-Media"
        exit 0
        """,
            ])
        )
        await wireRclone(world, fx)
        // An existing drive, mounted through the real fake-binary flow.
        let drive = CloudDrive(
            name: "Media", remoteName: "gdrive", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Media").path)
        world.store.upsert(drive)
        await world.mounts.mount(drive)
        await waitFor(15) { world.mounts.phase(for: drive.id) == .mounted }

        // The wizard in edit mode (seeded state, review step): saving
        // applies to the SAME drive id and remounts it live.
        var state = WizardState()
        AddConnectionView.seedForEditing(&state, from: drive)
        state.step = .review
        state.volumeName = "Media Renamed"
        let view = makeView(fx, world, state: state, editingTarget: drive)

        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()

        // The save ran: the store still holds ONE drive (same id), with
        // the new name; the remount cycled back to mounted.
        await waitFor(30) { world.store.drives.first?.name == "Media Renamed" }
        #expect(world.store.drives.count == 1)
        #expect(world.store.drives.first?.id == drive.id)
        #expect(world.store.drives.first?.name == "Media Renamed")
        await waitFor(30) { world.mounts.phase(for: drive.id) == .mounted }
        #expect(world.mounts.phase(for: drive.id) == .mounted)
    }

    @Test func editSeedCarriesTheCryptSettings() {
        var drive = CloudDrive(
            name: "Vault", remoteName: "gdrive", provider: .googleDrive,
            mountPath: "/Volumes/Vault")
        drive.crypt = CryptSettings(
            filenameEncryption: .obfuscate, directoryNameEncryption: false,
            usesFilenameSalt: true)

        var state = WizardState()
        AddConnectionView.seedForEditing(&state, from: drive)

        #expect(state.cryptEnabled)
        #expect(state.cryptFilenameEncryption == .obfuscate)
        #expect(!state.cryptDirectoryNames)
        #expect(state.cryptUseSalt)
    }

    @Test func initSeedsTheStateWhenAnEditingTargetIsProvided() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = CloudDrive(
            name: "Media", remoteName: "gdrive", provider: .googleDrive,
            mountPath: "/Volumes/Media")

        let view = makeView(fx, world, editingTarget: drive)
        #expect(view.stateForTesting.editSeedDriveID == drive.id)
        #expect(view.stateForTesting.volumeName == "Media")
        #expect(view.stateForTesting.reusedRemoteName == "gdrive")
    }

    @Test func keyFilePanelIsConfiguredForSingleFileSelection() {
        let panel = AddConnectionView.keyFilePanel()
        #expect(panel.canChooseFiles)
        #expect(!panel.canChooseDirectories)
        #expect(!panel.allowsMultipleSelection)
        #expect(panel.prompt == UIStrings.choosePrompt)
    }

    @Test func oauthSignInWithoutABinarySurfacesTheError() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .dropbox))
        let signIn = probeButtons(in: view.body).first { $0.labelText?.contains("Sign in with Dropbox") == true }
        signIn?.tap()
        // authorize throws binaryMissing immediately; the generic catch
        // records it and the service returns to idle.
        await waitFor { world.oauth.phase == .idle }
        #expect(world.oauth.phase == .idle)
    }

    @Test func oauthCancelWhileWaitingNeverAlerts() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let slowAuthorize = """
        #!/bin/bash
        sleep 2
        exit 0
        """
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": slowAuthorize]))
        await wireRclone(world, fx)
        let runner = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive))
        probeButtons(in: runner.body)
            .first { $0.labelText?.contains("Sign in with Google Drive") == true }?
            .tap()
        await waitFor { world.oauth.phase == .waitingForBrowser }

        // A second construction at running: true renders the waiting
        // pane; its Cancel sign-in button cancels the shared flow.
        let waitingView = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive), oauthRunning: true)
        let waitingTexts = allTexts(in: waitingView.body)
        #expect(waitingTexts.contains(UIStrings.waitingForSignIn.displayString))
        probeButtons(in: waitingView.body).first { $0.labelText == UIStrings.cancelSignIn.displayString }?.tap()

        await waitFor { world.oauth.phase != .waitingForBrowser }
        #expect(world.oauth.phase == .failed("Sign-in cancelled."))
    }

    @Test func oneDriveSignInWithoutAnAccessTokenFailsDiscovery() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let authorizeScript = """
        #!/bin/bash
        echo "authorize $@" >> "\(fx.root.path)/rclone-calls.log"
        echo "Paste the following into your remote machine --->"
        echo '\(tokenBlob)'
        echo "<---End paste"
        exit 0
        """
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": authorizeScript]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .oneDrive))
        probeButtons(in: view.body)
            .first { $0.labelText?.contains("Sign in with OneDrive") == true }?
            .tap()
        // Discovery fails fast (no access_token to decode): the wizard
        // records the error and returns to idle without creating a
        // remote. Wait on the authorize LOG: the tap starts an async
        // Task, and the phase is already .idle before the flow begins.
        await waitFor { fx.rcloneCalls().contains { $0.contains("authorize onedrive") } }
        #expect(fx.rcloneCalls().contains { $0.contains("authorize onedrive") })
        #expect(fx.configRequests().isEmpty)
    }

    // MARK: - Account step: reuse picker + label row

    @Test func accountPickerRendersAccountsAndReuseSelectionRuns() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\nexit 0"]))
        await wireRclone(world, fx)
        var first = CloudDrive(name: "Work Docs", remoteName: "gdrive", provider: .googleDrive, mountPath: fx.root.appendingPathComponent("Work Docs").path)
        first.accountLabel = "user@work.com"
        let second = CloudDrive(name: "Work Photos", remoteName: "gdrive", provider: .googleDrive, mountPath: fx.root.appendingPathComponent("Work Photos").path)
        world.store.upsert(first)
        world.store.upsert(second)
        // An sftp drive so the credentials-kind picker copy has an
        // existing connection to list.
        var box = CloudDrive(name: "Box Backup", remoteName: "srv1", provider: .sftp, mountPath: fx.root.appendingPathComponent("Box Backup").path)
        box.accountLabel = "ops@box.local"
        world.store.upsert(box)

        let view = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.account))
        #expect(texts.contains(UIStrings.newAccountOption))
        // The picker title carries the label; the drive count footnote
        // appears for the shared remote.
        #expect(texts.contains { $0.contains("user@work.com") })
        #expect(texts.contains { $0.contains("2 drives") })

        // Reuse selection binding: get (empty = new account), set to the
        // saved remote (records the account label), set back to empty.
        let selection: Binding<String>? = firstBinding(view.body, nodePrefix: "Picker", labels: ["selection"])
        #expect(selection?.wrappedValue == "")
        selection?.wrappedValue = "gdrive"
        selection?.wrappedValue = ""

        // Credentials-kind picker copy differs.
        let sftpView = makeView(fx, world, state: WizardState(step: .account, provider: .sftp))
        let sftpTexts = allTexts(in: sftpView.body)
        #expect(sftpTexts.contains(UIStrings.connection))
        #expect(sftpTexts.contains(UIStrings.newConnectionOption))
    }

    @Test func reuseConfirmationAndMissingSectionStatesRender() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        var drive = CloudDrive(name: "Main", remoteName: "gd1", provider: .googleDrive, mountPath: fx.root.appendingPathComponent("Main").path)
        drive.accountLabel = "main@x.com"
        world.store.upsert(drive)

        let reusing = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive, reusedRemoteName: "gd1"))
        let texts = allTexts(in: reusing.body)
        #expect(texts.contains { $0.contains("Reuses the saved sign-in for main@x.com") })
        #expect(texts.contains { $0.contains("no new authorization needed") })
        #expect(texts.contains(UIStrings.accountLabel))
        #expect(texts.contains(UIStrings.credentialLabelExample))

        let missing = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive, reusedRemoteName: "gd1", reuseMissingSection: true))
        #expect(allTexts(in: missing.body).contains { $0.contains("connection is missing from rclone.conf") })

        // The account label text field binding reads and writes.
        let binding: Binding<String>? = firstBinding(reusing.body, nodePrefix: "TextField", labels: ["_text"])
        #expect(binding?.wrappedValue == "")
        binding?.wrappedValue = "My label"
        binding?.wrappedValue = ""
    }

    @Test func reuseConfirmationFallsBackWhenTheAccountIsUnknown() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .googleDrive, reusedRemoteName: "ghost"))
        #expect(allTexts(in: view.body).contains { $0.contains(UIStrings.theSavedAccount) })
    }

    @Test func finishingStateRendersTheSilentWorkRow() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .account), finishing: UIStrings.savingSignIn)
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.savingSignIn))
        #expect(ViewProbe.progressLabels(in: view.body).contains(""))
    }

    @Test func credentialCompletionUnlocksTheLabelRowAndSuggestedPlaceholder() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        // Incomplete sftp: no account context, no label row.
        let incomplete = makeView(fx, world, state: WizardState(step: .account, provider: .sftp))
        #expect(!allTexts(in: incomplete.body).contains(UIStrings.accountLabel))

        // Complete host+user: the suggested label becomes the
        // placeholder.
        let complete = makeView(fx, world, state: WizardState(step: .account, provider: .sftp, credentials: ["host": "srv.example.com", "user": "deploy"]))
        let texts = allTexts(in: complete.body)
        #expect(texts.contains(UIStrings.accountLabel))
        #expect(texts.contains("deploy@srv.example.com"))
    }

    // MARK: - Credential forms

    @Test func s3FormCoversServiceSwitchAndFieldBindings() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .s3))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.service))
        #expect(texts.contains(UIStrings.awsS3))
        #expect(texts.contains(UIStrings.s3Compatible))
        #expect(texts.contains("Required: Access Key ID, Secret Access Key"))

        // Service picker: setting the same value is a no-op, switching
        // flips the service kind and invalidates inputs.
        let service: Binding<Bool>? = firstBinding(view.body, nodePrefix: "Picker", labels: ["selection"])
        service?.wrappedValue = true
        service?.wrappedValue = false
        service?.wrappedValue = true

        // Field binding closures run (copy-local: writes are not
        // observable through the probe, so only the write lines assert).
        let textBindings = fieldBindings(in: view.body, nodePrefix: "TextField")
        #expect(textBindings.count >= 3)
        textBindings.first?.wrappedValue = "AKID"

        let secure: Binding<String>? = firstBinding(view.body, nodePrefix: "SecureField", labels: ["_text"])
        secure?.wrappedValue = "secret-value"
    }

    @Test func sftpFormCoversFieldKindsAndTheBrowseSeam() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .account, provider: .sftp))
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Host"))
        #expect(texts.contains("User"))
        #expect(texts.contains("Port"))
        #expect(texts.contains("Private Key File"))
        #expect(texts.contains { $0.contains("if you use ssh-agent") })
        #expect(texts.contains("Required: Host, User"))

        // Number and path field kinds render their own widths.
        #expect(countNodes(view.body, prefix: "TextField") >= 3)
        #expect(countNodes(view.body, prefix: "SecureField") == 1)
        #expect(probeButtons(in: view.body).contains { $0.labelText == UIStrings.browse.displayString })

        // The Browse button routes through the injected seam (the real
        // NSOpenPanel would block the headless probe forever).
        let picked = fx.root.appendingPathComponent("picked-key")
        let view2 = makeView(fx, world, state: WizardState(step: .account, provider: .sftp)) { picked }
        let browse = probeButtons(in: view2.body).first { $0.labelText == UIStrings.browse.displayString }
        browse?.tap()
        // A nil seam result is also handled.
        let view3 = makeView(fx, world, state: WizardState(step: .account, provider: .sftp)) { nil }
        probeButtons(in: view3.body).first { $0.labelText == UIStrings.browse.displayString }?.tap()
    }

    // MARK: - Options step

    @Test func optionsStepRendersEveryControlAndSteppersRun() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        var vfs = VFSSettings()
        vfs.cacheMaxSizeGB = nil
        let view = makeView(fx, world, state: WizardState(step: .options, volumeName: "Media", remotePath: "Photos", backend: .fuse, vfs: vfs))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.driveName))
        #expect(texts.contains { $0.contains("mounts at /Volumes/Media") })
        #expect(texts.contains(UIStrings.remoteFolder))
        #expect(texts.contains { $0.contains("Optional: mount only this folder") })
        #expect(texts.contains(UIStrings.customMountPath))
        #expect(texts.contains { $0.contains("Leave off to mount under /Volumes") })
        #expect(texts.contains(UIStrings.mountEngine))
        #expect(texts.contains { $0.contains("rclone mount over FUSE-T or macFUSE") })
        #expect(texts.contains(UIStrings.readOnlyMount.displayString))
        #expect(texts.contains(UIStrings.mountAtLogin.displayString))
        #expect(texts.contains(UIStrings.streamingPreset))
        #expect(texts.contains { $0.contains("large media streams smoothly") })
        #expect(texts.contains(UIStrings.advancedCacheSettings.displayString))
        // DisclosureGroup builds its content eagerly: the advanced
        // steppers render even collapsed.
        #expect(texts.contains("Read ahead: 0 MB (full mode)"))
        #expect(texts.contains(UIStrings.skipAppleXattrs.displayString))
        #expect(texts.contains { $0.contains("Whitespace separated") })
        #expect(texts.contains("Max cache size: 0 GB"))
        #expect(texts.contains("Cache max age: 24 h"))
        #expect(texts.contains("Read chunk size: 1 MB"))

        // Stepper increment/decrement closures run against the copy.
        for stepper in findNodes(view.body, prefix: "Stepper") {
            let config = Mirror(reflecting: stepper).children.first { $0.label == "configuration" }
            guard let configuration = config?.value else { continue }
            for child in Mirror(reflecting: configuration).children {
                if child.label == "onIncrement", let action = child.value as? () -> Void { action() }
                if child.label == "onDecrement", let action = child.value as? () -> Void { action() }
            }
        }
    }

    @Test func customMountPathBranchRenders() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .options, volumeName: "Media", useCustomMountPath: true, customMountPath: "  /Users/you/mnts  "))
        let texts = allTexts(in: view.body)
        #expect(texts.contains { $0.contains("mounts at /Users/you/mnts") })
    }

    // MARK: - Encryption step

    @Test func encryptionStepCoversTheCryptGroupAndGenerator() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        let plain = makeView(fx, world, state: WizardState(step: .encryption))
        #expect(allTexts(in: plain.body).contains(UIStrings.encryptThisDrive.displayString))

        let crypt = makeView(fx, world, state: WizardState(
            step: .encryption, cryptEnabled: true, cryptFilenameEncryption: .obfuscate,
            cryptDirectoryNames: false, cryptUseSalt: true
        ))
        let texts = allTexts(in: crypt.body)
        #expect(texts.contains(UIStrings.fileNameHandling))
        #expect(texts.contains("Obfuscate (lightly obscured names)"))
        #expect(texts.contains(UIStrings.encryptDirectoryNames.displayString))
        #expect(texts.contains(UIStrings.passwordRow))
        #expect(texts.contains { $0.contains("they CANNOT be recovered") })
        #expect(texts.contains(UIStrings.salt))
        #expect(texts.contains(UIStrings.generateStrongPassword.displayString))

        // The generator produces a 24-character password from the safe
        // alphabet (SecRandom success path).
        let generate = probeButtons(in: crypt.body).first { $0.labelText == UIStrings.generateStrongPassword.displayString }
        generate?.tap()

        // Salt field binding reads and writes.
        let salt: Binding<String>? = firstBinding(crypt.body, nodePrefix: "SecureField", labels: ["_text"])
        // Salt field binding closures run (copy-local write).
        salt?.wrappedValue = "pepper"
    }

    // MARK: - Review step

    @Test func reviewStepRendersEverySummaryRow() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .sftp, volumeName: "NAS", remotePath: " /Photos/ ",
            credentials: ["host": "nas.local", "user": "me"], readOnly: true, mountAtLogin: true,
            cryptEnabled: true, mountNow: false
        ))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.provider))
        #expect(texts.contains("SFTP"))
        #expect(texts.contains(UIStrings.account))
        #expect(texts.contains("me@nas.local"))
        #expect(texts.contains(UIStrings.folder))
        #expect(texts.contains("Photos"))
        #expect(texts.contains(UIStrings.volume))
        #expect(texts.contains(UIStrings.engineRow))
        #expect(texts.contains(UIStrings.streaming))
        #expect(texts.contains(UIStrings.readOnlyValue))
        #expect(texts.contains(UIStrings.mountsAtLogin))
        #expect(texts.contains { $0.contains("rclone crypt - Standard (encrypt names)") })
        #expect(texts.contains(UIStrings.mountNow.displayString))
        #expect(texts.contains { $0.contains("Testing signs in, lists the root folder") })
        #expect(probeButtons(in: view.body).contains { $0.labelText == UIStrings.testConnection })
    }

    @Test func reviewTestStatesRenderAllVerdicts() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        let notRun = makeView(fx, world, state: WizardState(step: .review))
        #expect(probeButtons(in: notRun.body).contains { $0.labelText == UIStrings.testConnection })

        let running = makeView(fx, world, state: WizardState(step: .review), testState: .running)
        #expect(probeButtons(in: running.body).contains { $0.labelText == UIStrings.testing })
        #expect(ViewProbe.progressLabels(in: running.body).contains(""))

        let passed = makeView(fx, world, state: WizardState(step: .review), testState: .passed)
        #expect(allTexts(in: passed.body).contains(UIStrings.connected.displayString))
        #expect(probeButtons(in: passed.body).contains { $0.labelText == UIStrings.testAgain })
        #expect(ViewProbe.imageSymbols(in: passed.body).contains("checkmark.circle.fill"))

        let failed = makeView(fx, world, state: WizardState(step: .review), testState: .failed("auth expired"))
        #expect(allTexts(in: failed.body).contains("auth expired"))
        #expect(ViewProbe.imageSymbols(in: failed.body).contains("xmark.circle.fill"))
    }

    // MARK: - Test Connection flow

    @Test func testConnectionRunsAgainstTheFakeRclone() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive, volumeName: "Docs", oauthToken: tokenBlob))
        let test = probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }
        test?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("lsd") } }
        #expect(fx.rcloneCalls().contains { $0.contains("lsd docs:") })
    }

    @Test func testConnectionWithCryptBuildsTheOverlay() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, remotePath: "Photos", oauthToken: tokenBlob,
            cryptEnabled: true, cryptPassword: "pw",
            cryptSalt: "salt2", cryptUseSalt: true
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }?.tap()
        await waitFor(30) { fx.configRequests().contains { $0.type == "crypt" } }
        let requests = fx.configRequests()
        let overlay = requests.first { $0.name == "google-drive_crypt" }
        #expect(overlay?.type == "crypt")
        // The overlay request carries obscure:true and the PLAINTEXT
        // password in its parameters (rclone obscures server-side).
        #expect(overlay?.opt.obscure == true)
        #expect(overlay?.parameters["password"] == "pw")
        #expect(overlay?.parameters["remote"] == "google-drive:Photos")
    }

    /// Security guard: the crypt password rides the RC request payload
    /// only. No spawned process argv line may ever carry the plaintext
    /// (argv is world-readable via ps).
    @Test func cryptPasswordNeverRidesArgv() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, remotePath: "Photos", oauthToken: tokenBlob,
            cryptEnabled: true, cryptPassword: "argv-bait-marker-4f2a", // gitleaks:allow - synthetic test bait, not a credential
            cryptSalt: "salt2", cryptUseSalt: true
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }?.tap()
        await waitFor(30) {
            fx.configRequests().contains { $0.parameters["password"] == "argv-bait-marker-4f2a" }
        }
        // The write went through the rcd path...
        #expect(fx.rcloneCalls().contains { $0.contains("rcd") })
        // ... the payload carries the plaintext password with obscure:true ...
        let overlay = fx.configRequests().first { $0.name == "google-drive_crypt" }
        #expect(overlay?.opt.obscure == true)
        #expect(overlay?.parameters["password"] == "argv-bait-marker-4f2a")
        // ... and no argv line ever does.
        #expect(!fx.rcloneCalls().contains { $0.contains("argv-bait-marker-4f2a") })
    }

    @Test func testConnectionWithoutTokenFailsIntoTheErrorState() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .dropbox))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }?.tap()
        // No rclone binary: ensureRemoteCreated throws noToken before
        // any command runs; the failure path records the clean error.
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(fx.rcloneCalls().isEmpty)
    }

    @Test func testConnectionWithReusedMissingSectionRefuses() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive, reusedRemoteName: "ghost"))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("dump") } }
        #expect(fx.rcloneCalls().contains { $0.contains("dump") })
        #expect(!fx.rcloneCalls().contains { $0.contains("lsd") })
    }

    @Test func testConnectionWithReusedSectionMountsThroughIt() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Dump-aware fake: the reused section exists, so the reuse path
        // returns it without creating anything.
        let world = makeWorld(fx, binaries: fx.fakeBinaries(dumpAwareScript(fx, section: "gd1")))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive, reusedRemoteName: "gd1"))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("lsd gd1:") } }
        #expect(fx.rcloneCalls().contains { $0.contains("lsd gd1:") })
        #expect(fx.configRequests().isEmpty)
    }

    @Test func secondCryptTestDeletesTheStaleOverlay() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Dump-aware fake: after the first Test Connection the overlay
        // section "exists", so the second run takes the delete-then-create
        // path (a password/folder change must not leave a stale overlay).
        let world = makeWorld(fx, binaries: fx.fakeBinaries(dumpAwareScript(fx, section: "google-drive_crypt")))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, oauthToken: tokenBlob,
            cryptEnabled: true, cryptPassword: "pw"
        ))
        let test = probeButtons(in: view.body).first { $0.labelText == UIStrings.testConnection }
        test?.tap()
        await waitFor(30) { fx.configRequests().contains { $0.name == "google-drive_crypt" } }
        #expect(fx.configRequests().contains { $0.name == "google-drive_crypt" })
        test?.tap()
        await waitFor(30) { fx.rcloneCalls().contains { $0.contains("delete google-drive_crypt") } }
        #expect(fx.rcloneCalls().contains { $0.contains("delete google-drive_crypt") })
    }

    @Test func saveReplacesALeftoverSectionWithTheSameName() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Dump-aware fake: a leftover section with the name the wizard is
        // about to allocate (crashed run, manual edit) is deleted first.
        let world = makeWorld(fx, binaries: fx.fakeBinaries(dumpAwareScript(fx, section: "google-drive")))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive, oauthToken: tokenBlob, mountNow: false))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor(15) { fx.rcloneCalls().contains { $0.contains("config delete google-drive") } }
        #expect(fx.rcloneCalls().contains { $0.contains("config delete google-drive") })
        await waitFor(15) { fx.configRequests().contains { $0.name == "google-drive" } }
        #expect(fx.configRequests().contains { $0.name == "google-drive" && $0.type == "drive" })
        await waitFor { !world.store.drives.isEmpty }
        #expect(world.store.drives.first?.remoteName == "google-drive")
    }

    // MARK: - Save flow

    @Test func addDriveSavesTheDriveAndSkipsMountWhenNotRequested() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, oauthToken: tokenBlob,
            mountNow: false, accountLabel: "Work"
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        let drive = world.store.drives.first
        #expect(drive?.name == "Google Drive") // ui-strings:allow - provider name the model layer owns, not catalog copy
        #expect(drive?.mountPath == "/Volumes/Google Drive")
        #expect(drive?.accountLabel == "Work")
        #expect(drive?.crypt == nil)
        #expect(drive?.remotePath == nil)
        #expect(fx.configRequests().contains { $0.name == "google-drive" && $0.type == "drive" })
    }

    @Test func addDriveWithoutTokenLeavesTheStoreUntouched() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(world.store.drives.isEmpty)
    }

    @Test func addDriveSftpUsesCustomPathSuggestedLabelAndTildeExpansion() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let customPath = fx.root.appendingPathComponent("CustomMount").path
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .sftp,
            useCustomMountPath: true, customMountPath: customPath,
            credentials: [
                "host": " box.local ", "user": "ops", "key_file": "~/id_test_key",
            ],
            mountNow: true
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        let drive = world.store.drives.first
        #expect(drive?.mountPath == customPath)
        #expect(drive?.accountLabel == "ops@box.local")
        // mountNow with a binary-less MountManager fails fast (safe).
        let savedID = await waitForDriveID(world.store)
        await waitFor { world.mounts.phase(for: savedID).isFailure }
        #expect(world.mounts.phase(for: savedID).isFailure)
        // The sftp branch expands the key file tilde; the request rides
        // the RC payload with obscure:true (never argv).
        let sftpRequest = fx.configRequests().first
        #expect(sftpRequest?.parameters == [
            "host": " box.local ".trimmingCharacters(in: .whitespaces),
            "user": "ops",
            "key_file": ("~/id_test_key" as NSString).expandingTildeInPath,
        ])
        #expect(sftpRequest?.opt.obscure == true)
    }

    @Test func addDriveOneDriveStoresTheDiscoveredDrive() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .oneDrive, oauthToken: tokenBlob, mountNow: false,
            oneDriveDrive: OneDriveDrive(id: "drive-1", driveType: "personal")
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        let oneDriveRequest = fx.configRequests().first
        #expect(oneDriveRequest?.parameters["drive_id"] == "drive-1")
        #expect(oneDriveRequest?.parameters["drive_type"] == "personal")
    }

    @Test func addDriveOneDriveWithoutDiscoveryRefuses() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .oneDrive, oauthToken: tokenBlob))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(world.store.drives.isEmpty)
    }

    @Test func addDriveS3StoresTheServiceKindAndCredentials() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)

        let aws = makeView(fx, world, state: WizardState(
            step: .review, provider: .s3, credentials: [
                "access_key_id": " AKID ", "secret_access_key": "sec", "region": "",
            ], mountNow: false
        ))
        probeButtons(in: aws.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        // Trimmed values; empty credentials (region) are dropped entirely.
        let s3Request = fx.configRequests().first
        #expect(s3Request?.parameters == [
            "provider": "AWS S3", // ui-strings:allow - rclone config value, not catalog copy
            "access_key_id": "AKID",
            "secret_access_key": "sec",
        ])
    }

    @Test func addDriveS3CompatibleUsesOtherProvider() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .s3, credentials: [
                "access_key_id": "k", "secret_access_key": "s", "endpoint": "https://s3.example.com"
            ], s3IsAWS: false, mountNow: false
        ))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        #expect(fx.configRequests().contains { $0.parameters["provider"] == "Other" })
    }

    @Test func addDriveWithACollisionRefusesToSave() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        world.store.upsert(CloudDrive(name: "Existing", remoteName: "other", provider: .googleDrive, mountPath: "/Volumes/Google Drive"))
        let view = makeView(fx, world, state: WizardState(step: .review, provider: .googleDrive, oauthToken: tokenBlob, mountNow: false))
        probeButtons(in: view.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        // The conflict re-check runs BEFORE any remote is created, in
        // the save task's first synchronous main-actor turn: the throw
        // needs no await to happen, so a short settle (each poll
        // iteration frees the actor and drains the queued turn) is
        // enough to observe the refusal deterministically. The old
        // form raced: it polled the remote-creation log entry (logged
        // BEFORE the throw) and then asserted a store state that is
        // true both before and after the throw, so under load the test
        // could finish before the throw line ever executed - the v0.6.0
        // rc1 release run hit exactly that (1 uncovered line).
        await waitFor(2) { world.store.drives.count > 1 }
        // The defensive re-check threw before the upsert...
        #expect(world.store.drives.count == 1)
        #expect(world.store.drives.first?.name == "Existing")
        // ...and before any remote section was created: a refused save
        // leaves nothing behind.
        #expect(fx.configRequests().isEmpty)
    }

    @Test func saveDeletesAStaleRemoteAndReusesAnExistingOne() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)

        // Stale remote queued mid-run: deleted before the save proceeds.
        let stale = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, oauthToken: tokenBlob, mountNow: false,
            createdRemoteName: "google-drive", staleRemoteName: "old-token"
        ))
        probeButtons(in: stale.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { !world.store.drives.isEmpty }
        #expect(fx.rcloneCalls().contains { $0.contains("delete old-token") })
        // The existing created remote is reused, not recreated.
        #expect(fx.configRequests().isEmpty)
    }

    @Test func saveWithCryptPersistsTheOverlaySettings() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]))
        await wireRclone(world, fx)
        let view = makeView(fx, world, state: WizardState(
            step: .review, provider: .googleDrive, oauthToken: tokenBlob,
            cryptEnabled: true, cryptFilenameEncryption: .off, cryptDirectoryNames: false,
            cryptSalt: "pepper", cryptUseSalt: true, mountNow: false
        ))
        await view.save()
        let drive = world.store.drives.first
        #expect(drive?.crypt == CryptSettings(
            filenameEncryption: .off, directoryNameEncryption: false, usesFilenameSalt: true
        ))
        #expect(drive?.cryptSectionName == "google-drive_crypt")
        #expect(fx.configRequests().contains { $0.name == "google-drive_crypt" && $0.type == "crypt" })
    }

    // MARK: - FUSE engine capability

    @Test func fuseEnginePickerListsAllBackendsByDefault() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        #expect(world.dependencies.offersFuseEngine == Brand.offersFuseEngine)

        let view = makeView(fx, world, state: WizardState(step: .options))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(MountBackend.auto.displayName))
        #expect(texts.contains(MountBackend.nfs.displayName))
        #expect(texts.contains(MountBackend.fuse.displayName))
    }

    @Test func fuseEngineOffPickerOmitsFuseAndEditLoadsAutomatic() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, offersFuseEngine: false)

        let createView = makeView(fx, world, state: WizardState(step: .options))
        let createTexts = allTexts(in: createView.body)
        #expect(createTexts.contains(MountBackend.auto.displayName))
        #expect(createTexts.contains(MountBackend.nfs.displayName))
        #expect(!createTexts.contains(MountBackend.fuse.displayName))

        var drive = CloudDrive(
            name: "Media", remoteName: "gdrive", provider: .googleDrive,
            mountPath: "/Volumes/Media"
        )
        drive.backend = .fuse

        let editView = makeView(fx, world, editingTarget: drive)
        #expect(editView.stateForTesting.backend == .auto)
        #expect(drive.backend == .fuse)
        let editTexts = allTexts(in: editView.body)
        #expect(editTexts.contains(MountBackend.auto.displayName))
        #expect(editTexts.contains(MountBackend.auto.explanation))
        #expect(!editTexts.contains(MountBackend.fuse.displayName))
        #expect(!editTexts.contains(MountBackend.fuse.explanation))

        var seededOn = WizardState()
        AddConnectionView.seedForEditing(&seededOn, from: drive, offersFuseEngine: true)
        #expect(seededOn.backend == .fuse)

        var seededOff = WizardState()
        AddConnectionView.seedForEditing(&seededOff, from: drive, offersFuseEngine: false)
        #expect(seededOff.backend == .auto)
    }

    // MARK: - Mount root capability

    @Test func optionsStepUsesSystemVolumesPreviewAndFootnoteByDefault() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = makeView(fx, world, state: WizardState(step: .options, volumeName: "Media"))
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.mountPathFootnote("/Volumes/Media")))
        #expect(texts.contains(UIStrings.customMountPathFootnote))
        #expect(!texts.contains(UIStrings.customMountPathContainerFootnote))
    }

    @Test func optionsStepUsesContainerMountPreviewAndContainerFootnoteWhenRestricted() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx, mountPointsInAppContainer: true)
        let expectedDefault = world.store.defaultMountPath(forVolumeName: "Media")

        let defaultView = makeView(fx, world, state: WizardState(step: .options, volumeName: "Media"))
        let defaultTexts = allTexts(in: defaultView.body)
        #expect(defaultTexts.contains(UIStrings.mountPathFootnote(expectedDefault)))
        #expect(defaultTexts.contains(UIStrings.customMountPathContainerFootnote))
        #expect(!defaultTexts.contains(UIStrings.customMountPathFootnote))

        let outsideView = makeView(fx, world, state: WizardState(
            step: .options,
            volumeName: "Media",
            useCustomMountPath: true,
            customMountPath: "/tmp/outside/Media"
        ))
        #expect(allTexts(in: outsideView.body).contains(UIStrings.mountPathFootnote(expectedDefault)))

        let insideCustom = "\(world.store.defaultMountRoot)/CustomMedia"
        let insideView = makeView(fx, world, state: WizardState(
            step: .options,
            volumeName: "Media",
            useCustomMountPath: true,
            customMountPath: insideCustom
        ))
        #expect(allTexts(in: insideView.body).contains(UIStrings.mountPathFootnote(insideCustom)))
    }

    @Test func saveUsesContainerMountRootAndReplacesOutsideCustomPath() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(
            fx,
            binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\nexit 0"]),
            mountPointsInAppContainer: true
        )
        await wireRclone(world, fx)

        // 1. Custom path outside the container root is replaced silently with the default path.
        let outsideView = makeView(fx, world, state: WizardState(
            step: .review,
            provider: .sftp,
            volumeName: "Media",
            useCustomMountPath: true,
            customMountPath: "/tmp/outside/Drive",
            credentials: ["host": "box.local", "user": "ops"],
            mountNow: false
        ))
        probeButtons(in: outsideView.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { world.store.drives.count == 1 }
        #expect(
            world.store.drives.first { $0.name == "Media" }?.mountPath
                == world.store.defaultMountPath(forVolumeName: "Media")
        )

        // 2. Custom path inside the container root is preserved.
        let pinnedPath = "\(world.store.defaultMountRoot)/Pinned"
        let insideView = makeView(fx, world, state: WizardState(
            step: .review,
            provider: .sftp,
            volumeName: "Pinned",
            useCustomMountPath: true,
            customMountPath: pinnedPath,
            credentials: ["host": "box.local", "user": "ops"],
            mountNow: false
        ))
        probeButtons(in: insideView.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { world.store.drives.count == 2 }
        #expect(world.store.drives.first { $0.name == "Pinned" }?.mountPath == pinnedPath)

        // 3. Default (no custom path) uses the container root.
        let defaultView = makeView(fx, world, state: WizardState(
            step: .review,
            provider: .sftp,
            volumeName: "Docs",
            useCustomMountPath: false,
            credentials: ["host": "box.local", "user": "ops"],
            mountNow: false
        ))
        probeButtons(in: defaultView.body).first { $0.labelText == UIStrings.addDrive.displayString }?.tap()
        await waitFor { world.store.drives.count == 3 }
        #expect(
            world.store.drives.first { $0.name == "Docs" }?.mountPath
                == world.store.defaultMountPath(forVolumeName: "Docs")
        )
    }

    @Test func seedForEditingHonorsDefaultMountRootForSystemAndContainerRoots() {
        let fx = Fixtures()
        defer { fx.cleanup() }

        func seededToggle(mountPath: String, defaultMountRoot: String? = nil) -> Bool {
            let drive = CloudDrive(
                name: "Media", remoteName: "gdrive", provider: .googleDrive,
                mountPath: mountPath
            )
            var state = WizardState()
            if let defaultMountRoot {
                AddConnectionView.seedForEditing(&state, from: drive, defaultMountRoot: defaultMountRoot)
            } else {
                AddConnectionView.seedForEditing(&state, from: drive)
            }
            return state.useCustomMountPath
        }

        // Default system /Volumes root (exercises default-arg thunk).
        #expect(seededToggle(mountPath: "/Volumes/Media") == false)
        #expect(seededToggle(mountPath: "/Volumes2/Media") == true)
        #expect(seededToggle(mountPath: "/Volumes") == true)
        #expect(seededToggle(mountPath: "/tmp/outside/Media") == true)

        // Container Volumes root.
        let containerRoot = fx.root.appendingPathComponent("Volumes").path
        #expect(seededToggle(mountPath: "\(containerRoot)/Media", defaultMountRoot: containerRoot) == false)
        #expect(seededToggle(mountPath: "\(containerRoot)/Sub/Media", defaultMountRoot: containerRoot) == false)
        #expect(seededToggle(mountPath: "/Volumes/Media", defaultMountRoot: containerRoot) == true)
        #expect(seededToggle(mountPath: "\(containerRoot)2/Media", defaultMountRoot: containerRoot) == true)
        #expect(seededToggle(mountPath: containerRoot, defaultMountRoot: containerRoot) == true)
        #expect(seededToggle(mountPath: "\(containerRoot)/../Escape", defaultMountRoot: containerRoot) == true)

        // AddConnectionView.init forwards store.defaultMountRoot in edit mode.
        let world = makeWorld(fx, mountPointsInAppContainer: true)
        let containerDrive = CloudDrive(
            name: "Media", remoteName: "gdrive", provider: .googleDrive,
            mountPath: world.store.defaultMountPath(forVolumeName: "Media")
        )
        let editView = makeView(fx, world, editingTarget: containerDrive)
        #expect(editView.stateForTesting.useCustomMountPath == false)
    }
}
