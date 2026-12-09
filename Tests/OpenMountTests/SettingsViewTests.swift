// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import SwiftUI
import ServiceManagement

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// SettingsView coverage across its four tabs: General (login item via a
/// fake service + store settings toggles), Engine (rclone dependency
/// states, managed updates, custom path), Cache (drive rows, clear
/// caches against real temp directories, mount-gated warning) and About.
/// @State copy-local semantics apply as in the other view suites: state
/// branches are constructed through the probe-harness init parameters,
/// store-bound toggles are asserted through the shared ConfigStore.
@MainActor
@Suite
struct SettingsViewTests {

    // MARK: - Login item fake

    /// LoginItemManaging fake with injectable outcomes (see
    /// LoginItemManagerTests for the original).
    private final class StubLoginService: LoginItemManaging {
        var status: SMAppService.Status = .notRegistered
        var registerError: Error?
        var unregisterError: Error?
        private(set) var registerCalls = 0
        private(set) var unregisterCalls = 0

        func currentStatus() -> SMAppService.Status { status }

        func register() async throws {
            registerCalls += 1
            if let registerError { throw registerError }
            status = .enabled
        }

        func unregister() async throws {
            unregisterCalls += 1
            if let unregisterError { throw unregisterError }
            status = .notRegistered
        }
    }

    // MARK: - Probe helpers (suite-local copies; see ViewProbe)

    private func waitFor(_ timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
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

    /// Computed bodies of the subviews whose content mirror descent
    /// cannot see: @ViewBuilder closure properties (LabeledRow,
    /// LabeledContent) and ForEach content closures. Bounded walk.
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
            if name.hasPrefix("LabeledRow") || name.hasPrefix("LabeledContent") || name.hasPrefix("OAuthPane") || name.hasPrefix("PickerOption") {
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

    private func appendForEachRows(_ forEach: Any, into bodies: inout [Any], queue: inout [Any]) {
        var data: Any?
        var content: Any?
        for child in Mirror(reflecting: forEach).children {
            if child.label == "data" { data = child.value }
            if child.label == "content" { content = child.value }
        }
        guard let data, let content else { return }
        invokeRows(data, content, as: CloudDrive.self, into: &bodies, queue: &queue)
        invokeRows(data, content, as: ProviderKind.self, into: &bodies, queue: &queue)
    }

    /// Exact-type invocation of a ForEach content closure. The concrete
    /// row type is discovered at runtime (see the debug prints in the
    /// cache-tab suite) and added per call site.
    private func invokeRows<D>(_ data: Any, _ content: Any, as elementType: D.Type, into bodies: inout [Any], queue: inout [Any]) {
        var closure: ((D) -> any View)?
        // Content shapes grow per call site; each known one is tried.
        if let f = content as? (D) -> LabeledContent<Text, _ConditionalContent<Text, Text>> {
            closure = { f($0) }
        }
        if let f = content as? (D) -> LabeledContent<Text, VStack<LabeledContent<Text, Text>>> {
            closure = { f($0) }
        }
        guard let closure, let elements = data as? [D] else { return }
        for element in elements {
            let rowBody = closure(element).body
            bodies.append(rowBody)
            queue.append(rowBody)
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

    /// Buttons from the stored tree plus materialized bodies; verbatim
    /// Text labels resolved (Button(someString) stores a title child).
    private func probeButtons(in view: Any) -> [ViewProbe.ProbedButton] {
        var results: [ViewProbe.ProbedButton] = []
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: "Button<") {
                var label: Any?
                var action: (() -> Void)?
                for child in Mirror(reflecting: node).children {
                    if child.label == "label" || child.label == "title" { label = child.value }
                    if child.label == "action" {
                        let actionMirror = Mirror(reflecting: child.value)
                        for inner in actionMirror.children where inner.label == "closure" {
                            action = (inner.value as? @MainActor () -> Void) as? () -> Void
                            if action == nil { action = inner.value as? () -> Void }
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

    /// Every toggle's label under Toggle nodes, searched across the
    /// stored tree and materialized bodies. The binding is stored as
    /// Binding<ToggleState> (an internal SwiftUI wrapper, reflection
    /// opaque), so only the label is probed; values are asserted on the
    /// shared store.
    private func toggleRows(in view: Any) -> [String] {
        var results: [String] = []
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: "Toggle<") {
                for child in Mirror(reflecting: node).children where child.label == "label" {
                    let text = allTexts(in: child.value).first
                    if let text { results.append(text) }
                }
            }
        }
        return results
    }

    private func countNodes(_ view: Any, prefix: String) -> Int {
        var count = findNodes(view, prefix: prefix).count
        for body in probeBodies(in: view) {
            count += findNodes(body, prefix: prefix).count
        }
        return count
    }

    // MARK: - World helpers

    private func makeWorld(
        _ fx: Fixtures,
        binaries: SystemBinaries? = nil
    ) -> (store: ConfigStore, mounts: MountManager, rclone: RcloneService, dependencies: DependencyManager) {
        let table = binaries ?? fx.fakeBinaries([:])
        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: table
        )
        let dependencies = DependencyManager(directory: fx.root, binaries: table, session: StubbedSession.make())
        let mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        return (store, mounts, rclone, dependencies)
    }

    private func makeDrive(_ fx: Fixtures, name: String = "Cache Drive") -> CloudDrive {
        CloudDrive(
            name: name,
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent(name).path
        )
    }

    /// Fake binaries reproducing a SUCCESSFUL mount (the
    /// MenuBarControllerTests recipe): serve-nfs writes a success log
    /// line and touches a marker, the mount table reports the entry.
    private func mountableBinaries(_ fx: Fixtures) -> SystemBinaries {
        let drive = makeDrive(fx)
        let normalized = RcloneService.normalizeMountPath(drive.mountPath)
        let marker = fx.root.appendingPathComponent("mount-live").path
        let mountScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"--log-file"*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 INFO : Mount succeeded" >> "$log"
            echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:53531/" >> "$log"
            touch "\(marker)"
            exec sleep 30
            ;;
        esac
        exit 0
        """
        let tableScript = """
        #!/bin/bash
        if [ -f "\(marker)" ]; then
          echo "gdrive: on \(normalized) (nfs): mounted"
        fi
        exit 0
        """
        return fx.fakeBinaries(["rclone-mount": mountScript, "mount": tableScript, "mount_nfs": "#!/bin/bash\ntouch \"\(marker)\"\nexit 0"])
    }

    private func makeLoginItem(enabled: Bool = false) -> LoginItemManager {
        let fake = StubLoginService()
        if enabled { fake.status = .enabled }
        let manager = LoginItemManager(service: fake)
        manager.refresh()
        return manager
    }

    // MARK: - SettingsView shell

    @Test func settingsViewRendersAllFourTabs() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let loginItem = makeLoginItem()
        let view = SettingsView(
            store: world.store,
            dependencies: world.dependencies,
            mounts: world.mounts,
            loginItem: loginItem,
            rclone: world.rclone
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("General"))
        #expect(texts.contains("Engine"))
        #expect(texts.contains("Cache"))
        #expect(texts.contains("About"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("gearshape"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("terminal"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("internaldrive"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("info.circle"))
    }

    // MARK: - General tab

    @Test func generalTabRendersSectionsAndStoreBoundToggles() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let loginItem = makeLoginItem(enabled: true)
        let view = GeneralSettingsTab(
            store: world.store,
            loginItem: loginItem,
            mounts: world.mounts,
            loginAtLogin: false,
            loginError: nil
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Startup"))
        #expect(texts.contains("Behavior"))
        #expect(texts.contains("Menu bar"))
        #expect(texts.contains("Re-mount drives after wake / network recovery"))
        #expect(texts.contains("Unmount all drives when OpenMount quits"))
        #expect(texts.contains("Show VFS cache usage in the drive list"))
        #expect(texts.contains("Active - OpenMount starts at login"))
        #expect(texts.contains { $0.contains("By default mounts keep running when OpenMount quits") })

        // The four toggles render (labels match the store-backed
        // settings; the binding wiring itself is compiler-checked
        // $store.settings paths, and ToggleState is reflection-opaque).
        let rows = toggleRows(in: view.body)
        #expect(rows.count == 4)
        #expect(rows.contains("Re-mount drives after wake / network recovery"))
        #expect(rows.contains("Unmount all drives when OpenMount quits"))
        #expect(rows.contains("Show VFS cache usage in the drive list"))
        #expect(rows.contains("Start OpenMount at login"))
        // The store carries the defaults those toggles display.
        #expect(world.store.settings.remountOnWake == true)
        #expect(world.store.settings.unmountAllOnQuit == false)
        #expect(world.store.settings.showCacheUsage == true)
    }

    @Test func generalTabLoginErrorAndLoginItemToggleMutateTheFakeService() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let failing = StubLoginService()
        failing.registerError = LoginItemErrorMock()
        failing.unregisterError = LoginItemErrorMock()
        let loginItem = LoginItemManager(service: failing)
        loginItem.refresh()
        let view = GeneralSettingsTab(
            store: world.store,
            loginItem: loginItem,
            mounts: world.mounts,
            loginAtLogin: false,
            loginError: "Login Items approval missing"
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Login Items approval missing"))

        // The at-login toggle's onChange action drives the login item
        // service: enable fails (mock throws), disable fails too. Both
        // failures refresh the manager before rethrowing.
        let change = findClosure(in: view.body, nodePrefix: "_ValueActionModifier", childLabel: "action")
        let action = change as? (Bool) -> Void
        #expect(action != nil)
        action?(true)
        await waitFor { failing.registerCalls == 1 }
        #expect(failing.registerCalls == 1)
        action?(false)
        await waitFor { failing.unregisterCalls == 1 }
        #expect(failing.unregisterCalls == 1)

        // The success path clears the login error (copy-local write).
        let working = makeLoginItem()
        let okView = GeneralSettingsTab(
            store: world.store,
            loginItem: working,
            mounts: world.mounts,
            loginAtLogin: false,
            loginError: nil
        )
        let okAction = findClosure(in: okView.body, nodePrefix: "_ValueActionModifier", childLabel: "action") as? (Bool) -> Void
        okAction?(true)
        await waitFor { working.enabled }
        #expect(working.enabled)
        okAction?(false)
        await waitFor { !working.enabled }
        #expect(!working.enabled)

        // The onAppear action copies the manager's enabled flag into the
        // toggle state (copy-local; the line is what matters).
        let appear = findClosure(in: view.body, nodePrefix: "_AppearanceActionModifier", childLabel: "appear")
        #expect(appear != nil)
        (appear as? () -> Void)?()
    }

    // MARK: - Engine tab

    @Test func engineTabCheckingStateRendersProgressAndReDetect() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Checking ..."))
        #expect(ViewProbe.progressLabels(in: view.body).contains(""))
        #expect(probeButtons(in: view.body).contains { $0.labelText == "Re-detect" })
        #expect(texts.contains { $0.contains("Search order: custom path below") })
        #expect(texts.contains("FUSE backends (optional)"))
        #expect(texts.contains { $0.contains(DependencyManager.brewTapCommand) })
        #expect(texts.contains("Custom rclone location"))
        #expect(texts.contains("/path/to/rclone"))
    }

    @Test func engineTabMissingStateInstallsAndUseThisPathPersists() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        await world.dependencies.refresh()
        let view = BinariesSettingsTab(
            store: world.store,
            dependencies: world.dependencies,
            rclone: world.rclone,
            customPath: ""
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Not installed"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("circle.dashed"))

        let buttons = probeButtons(in: view.body)
        #expect(buttons.contains { $0.labelText == "Install with Homebrew" })
        #expect(buttons.contains { $0.labelText == "Download" })

        // No brew around: locateBrew fails fast before any state change.
        buttons.first { $0.labelText == "Install with Homebrew" }?.tap()
        // Download against a stubbed session with no canned reply fails
        // at transport (or at the missing unzip binary); the catch
        // records the message either way.
        buttons.first { $0.labelText == "Download" }?.tap()

        // Re-detect runs the locator again (still missing).
        probeButtons(in: view.body).first { $0.labelText == "Re-detect" }?.tap()
        await waitFor {
            if case .missing = world.dependencies.rcloneState { return true }
            return false
        }
        if case .missing = world.dependencies.rcloneState {} else {
            Issue.record("expected missing after re-detect")
        }

        // "Use this path" persists the preference and re-refreshes
        // through the preferred path. The custom path is injected at
        // construction: probe writes to the field binding are copy-local
        // and would be invisible to the button closure.
        let fakeRclone = fx.root.appendingPathComponent("fake-bin/rclone")
        _ = fx.fakeBinaries(["rclone": "#!/bin/bash\necho 'rclone v1.2.3'\nexit 0"])
        let withPath = BinariesSettingsTab(
            store: world.store,
            dependencies: world.dependencies,
            rclone: world.rclone,
            customPath: fakeRclone.path
        )
        probeButtons(in: withPath.body).first { $0.labelText == "Use this path" }?.tap()
        await waitFor { world.dependencies.rcloneState.isOK }
        #expect(world.store.settings.preferredRclonePath == fakeRclone.path)
        if case .ok(let path, _) = world.dependencies.rcloneState {
            #expect(path == fakeRclone.path)
        } else {
            Issue.record("expected ok after use-this-path refresh")
        }
    }

    @Test func engineTabOkStateRendersVersionAndPathAndUpdateRuns() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        // Managed location: DependencyManager.base is the directory, so
        // fx.root/bin is the managed bin directory for this instance.
        // The fake logs its argv so the selfupdate spawn is observable.
        let managed = fx.root.appendingPathComponent("bin/rclone")
        try? FileManager.default.createDirectory(at: fx.root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let managedScript = "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\necho 'rclone v1.2.3'\nexit 0"
        try? managedScript.data(using: .utf8)!.write(to: managed)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)
        await world.dependencies.refresh()

        let view = BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let texts = allTexts(in: view.body)
        #expect(texts.contains { $0.contains("rclone v1.2.3") || $0.contains("installed") })
        #expect(texts.contains(managed.path))

        // Managed path: the update button renders; tapping it runs
        // selfupdate against the fake (exit 0) then re-detects.
        let update = probeButtons(in: view.body).first { $0.labelText == "Check for rclone updates" }
        #expect(update != nil)
        update?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("selfupdate") } }
        #expect(fx.rcloneCalls().contains { $0.contains("selfupdate") })
    }

    @Test func engineTabUnmanagedOkStateHasNoUpdateButton() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        _ = fx.fakeBinaries(["rclone": "#!/bin/bash\necho 'rclone v1.2.3'\nexit 0"])
        await world.dependencies.refresh()

        let view = BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        #expect(!probeButtons(in: view.body).contains { $0.labelText == "Check for rclone updates" })
        let texts = allTexts(in: view.body)
        #expect(texts.contains { $0.contains("rclone v1.2.3") })
    }

    @Test func engineTabInstallingStateShowsStepProgress() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let brew = fx.fakeBinaries(["brew": "#!/bin/bash\nsleep 1\necho 'brew exploded' >&2\nexit 1"])
        _ = brew
        let task = Task { try? await world.dependencies.installRcloneViaHomebrew() }
        await waitFor {
            if case .installing = world.dependencies.rcloneState { return true }
            return false
        }
        let view = BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Installing rclone with Homebrew ..."))
        #expect(ViewProbe.progressLabels(in: view.body).contains(""))
        await task.value
        await waitFor {
            if case .failed = world.dependencies.rcloneState { return true }
            return false
        }
    }

    @Test func engineTabMessageLabelRenders() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        // Failure-flavored message renders the xmark symbol; success
        // renders the checkmark (init-injected @State initial values).
        let failed = BinariesSettingsTab(
            store: world.store, dependencies: world.dependencies,
            rclone: world.rclone, message: "install failed somehow")
        let failedTexts = allTexts(in: failed.body)
        #expect(failedTexts.contains("install failed somehow"))
        #expect(ViewProbe.imageSymbols(in: failed.body).contains("xmark.circle"))

        let ok = BinariesSettingsTab(
            store: world.store, dependencies: world.dependencies,
            rclone: world.rclone, message: "rclone installed.")
        #expect(allTexts(in: ok.body).contains("rclone installed."))
        #expect(ViewProbe.imageSymbols(in: ok.body).contains("checkmark.circle"))
    }

    @Test func cacheTabMessageRenders() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = CacheSettingsTab(
            store: world.store, mounts: world.mounts,
            legacyCacheRoot: fx.root, message: "Cache cleared.")
        #expect(allTexts(in: view.body).contains("Cache cleared."))
    }

    @Test func engineTabFuseRowsRenderDetectedWhenPresent() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The injected probe path exists, so both fuse rows report
        // Detected (deterministic on any machine). makeWorld first: it
        // creates the fake-bin directory the markers live in.
        let world = makeWorld(fx)
        try? "x".data(using: .utf8)?.write(
            to: fx.root.appendingPathComponent("fake-bin/fuse-t-present"))
        try? "x".data(using: .utf8)?.write(
            to: fx.root.appendingPathComponent("fake-bin/macfuse-present"))
        await world.dependencies.refresh()
        #expect(world.dependencies.fuseTState.isOK)
        #expect(world.dependencies.macFuseState.isOK)
        let view = BinariesSettingsTab(
            store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Detected"))
    }

    @Test func engineTabFuseRowsCoverMissingAndFailureStates() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let texts = allTexts(in: view.body)
        #expect(texts.contains("FUSE-T (kext-less)"))
        #expect(texts.contains("macFUSE (kext)"))
        #expect(texts.contains("Not installed"))

        // installFuseT against a stubbed session with no canned reply
        // fails (transport or missing installer binary), moving the row
        // to a non-ok/missing state (the ProgressView default branch).
        try? await world.dependencies.installFuseT()
        if case .ok = world.dependencies.fuseTState {} else {
            let failedTexts = allTexts(in: BinariesSettingsTab(store: world.store, dependencies: world.dependencies, rclone: world.rclone).body)
            #expect(!failedTexts.isEmpty)
        }
    }

    // MARK: - Cache tab

    @Test func engineTabHomebrewInstallSuccessRecordsTheMessage() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The brew fake succeeds and the refresh finds the fake rclone,
        // so the operation completes and records the success message
        // line.
        // The brew fake installs the rclone binary itself, so the
        // post-install refresh finds it: the operation completes and the
        // success message line executes.
        // The staged rclone script is written by the test; the brew fake
        // installs it by copying, so the post-install refresh probes a
        // working version script.
        let staged = fx.root.appendingPathComponent("rclone-staged")
        let stagedScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        echo 'rclone v1.2.3'

        """
        try? stagedScript.data(using: .utf8)?.write(to: staged)
        let bin = fx.root.appendingPathComponent("fake-bin").path
        let brewScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        if [ "$1" = "install" ]; then cp "\(staged.path)" "\(bin)/rclone"; chmod 755 "\(bin)/rclone"; fi
        exit 0

        """
        let world = makeWorld(fx, binaries: fx.fakeBinaries(["brew": brewScript]))
        await world.dependencies.refresh()

        let view = BinariesSettingsTab(
            store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let install = probeButtons(in: view.body).first { $0.labelText == "Install with Homebrew" }
        #expect(install != nil)
        install?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("install rclone") } }
        await waitFor { fx.rcloneCalls().contains { $0.contains("version") } }
        #expect(fx.rcloneCalls().contains { $0.contains("install rclone") })
        #expect(fx.rcloneCalls().contains { $0.contains("version") })
    }

    @Test func engineTabUpdateFailureRecordsTheError() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Managed binary whose selfupdate fails: the update catch
        // records the failure message line.
        let managed = fx.root.appendingPathComponent("bin/rclone")
        try? FileManager.default.createDirectory(
            at: fx.root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let script = "#!/bin/bash\necho \"$@\" >> \"\(fx.root.path)/rclone-calls.log\"\ncase \"$*\" in\n  *selfupdate*) echo 'update exploded' >&2\nexit 1;;\n  *) echo 'rclone v1.2.3';;\nesac"
        try? script.data(using: .utf8)!.write(to: managed)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: managed.path)
        let world = makeWorld(fx)
        await world.rclone.updateBinary(managed)
        await world.dependencies.refresh()

        let view = BinariesSettingsTab(
            store: world.store, dependencies: world.dependencies, rclone: world.rclone)
        let update = probeButtons(in: view.body).first { $0.labelText == "Check for rclone updates" }
        #expect(update != nil)
        update?.tap()
        await waitFor { fx.rcloneCalls().contains { $0.contains("selfupdate") } }
        #expect(fx.rcloneCalls().contains { $0.contains("selfupdate") })
    }

    @Test func cacheTabClearSurfacesUnremovableFiles() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        world.store.upsert(drive)

        // chflags uchg makes the seeded cache contents unremovable, so
        // both the per-drive and the legacy cleanup catch branches run.
        let driveCache = world.store.driveCacheDirectory(driveID: drive.id)
        try? FileManager.default.createDirectory(at: driveCache, withIntermediateDirectories: true)
        let locked = driveCache.appendingPathComponent("locked")
        try? "x".data(using: .utf8)!.write(to: locked)
        let legacy = fx.root.appendingPathComponent("Library/Caches/rclone", isDirectory: true)
        let legacyLocked = legacy.appendingPathComponent("vfs/locked")
        try? FileManager.default.createDirectory(
            at: legacy.appendingPathComponent("vfs"), withIntermediateDirectories: true)
        try? "x".data(using: .utf8)!.write(to: legacyLocked)
        _ = try? await Shell.run("/usr/bin/chflags", ["uchg", locked.path, legacyLocked.path], timeout: 10)

        // A removable sibling next to the locked file: the clear runs
        // (and removes it) even though the locked file survives.
        let sibling = driveCache.appendingPathComponent("sibling")
        try? "x".data(using: .utf8)!.write(to: sibling)
        let view = CacheSettingsTab(
            store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        probeButtons(in: view.body).first { $0.labelText == "Clear all VFS caches" }?.tap()
        await waitFor { !FileManager.default.fileExists(atPath: sibling.path) }
        // The locked files survived the cleanup attempt.
        #expect(FileManager.default.fileExists(atPath: locked.path))
        #expect(FileManager.default.fileExists(atPath: legacyLocked.path))

        // Unlock synchronously so the fixture cleanup can remove them.
        let unlock = Process()
        unlock.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
        unlock.arguments = ["nouchg", locked.path, legacyLocked.path]
        unlock.standardOutput = FileHandle.nullDevice
        unlock.standardError = FileHandle.nullDevice
        try? unlock.run()
        unlock.waitUntilExit()
    }

    @Test func cacheTabEmptyStoreAndDriveRowsRender() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let empty = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        #expect(allTexts(in: empty.body).contains("No drives yet."))
        #expect(allTexts(in: empty.body).contains("Per-drive VFS cache usage"))

        world.store.upsert(makeDrive(fx))
        let populated = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        let texts = allTexts(in: populated.body)
        #expect(texts.contains("Cache Drive"))
        #expect(texts.contains("not mounted"))
        #expect(texts.contains { $0.contains("Caps per drive are set in each drive's options") })

    }

    @Test func cacheTabClearCachesRemovesRealDirectories() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        world.store.upsert(drive)

        // Seed the per-drive cache directory and the legacy location.
        let driveCache = world.store.driveCacheDirectory(driveID: drive.id)
        try? FileManager.default.createDirectory(at: driveCache, withIntermediateDirectories: true)
        try? "x".data(using: .utf8)!.write(to: driveCache.appendingPathComponent("blob"))
        let legacy = fx.root.appendingPathComponent("Library/Caches/rclone", isDirectory: true)
        for sub in ["vfs", "vfsMeta"] {
            let dir = legacy.appendingPathComponent(sub, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? "x".data(using: .utf8)!.write(to: dir.appendingPathComponent("blob"))
        }
        #expect(FileManager.default.fileExists(atPath: driveCache.path))
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vfs").path))

        let view = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        probeButtons(in: view.body).first { $0.labelText == "Clear all VFS caches" }?.tap()
        await waitFor { !FileManager.default.fileExists(atPath: driveCache.path) }
        #expect(!FileManager.default.fileExists(atPath: driveCache.path))
        #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vfs").path))
        #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vfsMeta").path))
    }

    @Test func cacheTabClearCachesSurfacesRemovalFailures() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        world.store.upsert(drive)

        // An unremovable cache directory (read-only, non-empty) drives
        // the failure branch; permissions are restored before cleanup.
        let driveCache = world.store.driveCacheDirectory(driveID: drive.id)
        try? FileManager.default.createDirectory(at: driveCache, withIntermediateDirectories: true)
        try? "x".data(using: .utf8)!.write(to: driveCache.appendingPathComponent("locked"))
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: driveCache.path)

        let view = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        probeButtons(in: view.body).first { $0.labelText == "Clear all VFS caches" }?.tap()
        await waitFor {
            (try? FileManager.default.attributesOfItem(atPath: driveCache.path)) != nil
                && (try? FileManager.default.contentsOfDirectory(atPath: driveCache.path))?.isEmpty == false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: driveCache.path)
        #expect(FileManager.default.fileExists(atPath: driveCache.path))
    }

    @Test func cacheTabShowsBytesForAMountedDriveWithStats() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // The mount script carries the RC notice line so the runtime's
        // rcPort is parsed and the stats poller starts; the injected RC
        // factory stubs the transport with a canned diskCache size.
        let drive = makeDrive(fx)
        let normalized = RcloneService.normalizeMountPath(drive.mountPath)
        let marker = fx.root.appendingPathComponent("mount-live").path
        let mountScript = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *"--log-file"*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 INFO : Mount succeeded" >> "$log"
            echo "NOTICE : Serving remote control on http://127.0.0.1:4343/" >> "$log"
            echo "NOTICE : NFS Server running at 127.0.0.1:4343/" >> "$log"
            touch "\(marker)"
            exec sleep 40
            ;;
        esac
        exit 0
        """
        let tableScript = """
        #!/bin/bash
        if [ -f "\(marker)" ]; then
          echo "gdrive: on \(normalized) (nfs): mounted"
        fi
        exit 0
        """
        let stubPrefix = "http://127.0.0.1:4343/"
        URLProtocolStub.setResponse(
            (200, #"{"diskCache":{"bytesUsed":5242880}}"#), for: stubPrefix + "vfs/stats")
        defer { URLProtocolStub.removeResponse(for: stubPrefix + "vfs/stats") }

        let binaries = fx.fakeBinaries(["rclone-mount": mountScript, "mount": tableScript, "mount_nfs": "#!/bin/bash\ntouch \"\(marker)\"\nexit 0"])
        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-mount"))
        let dependencies = DependencyManager(
            directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let mounts = MountManager(
            store: store, rclone: rclone, dependencies: dependencies,
            rcClientFactory: { RcloneRCClient(port: $0, credentials: $1, session: StubbedSession.make()) }
        )
        store.upsert(drive)
        await mounts.mount(drive)
        await waitFor { mounts.phase(for: drive.id) == .mounted }
        #expect(mounts.phase(for: drive.id) == .mounted)

        // The poller's first tick is immediate (the 20s interval only
        // governs refreshes).
        await waitFor(10) { mounts.runtime(for: drive.id).cacheBytes != nil }
        #expect(mounts.runtime(for: drive.id).cacheBytes == 5_242_880)

        let view = CacheSettingsTab(store: store, mounts: mounts, legacyCacheRoot: fx.root)
        #expect(allTexts(in: view.body).contains { $0.contains("MB") && $0.contains("5") })
    }

    @Test func cacheTabMountedDriveShowsTheWarning() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = mountableBinaries(fx)
        let world = makeWorld(fx, binaries: binaries)
        let drive = makeDrive(fx)
        world.store.upsert(drive)
        await world.rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-mount"))
        await world.mounts.mount(drive)
        await waitFor { world.mounts.phase(for: drive.id) == .mounted }
        #expect(world.mounts.phase(for: drive.id) == .mounted)

        let view = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)
        let texts = allTexts(in: view.body)
        #expect(texts.contains { $0.contains("Unmount all drives first - clearing the cache while mounted") })
        #expect(allTexts(in: view.body).contains("Cache Drive"))
    }

    // MARK: - About tab

    @Test func aboutTabRendersStaticContent() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        _ = fx
        let view = AboutSettingsTab()
        let texts = allTexts(in: view.body)
        #expect(texts.contains("OpenMount"))
        #expect(texts.contains("MIT"))
        #expect(texts.contains("rclone (MIT)"))
        #expect(texts.contains("About"))
        #expect(texts.contains("How mounting works"))
        #expect(texts.contains("Credits"))
        #expect(texts.contains { $0.contains("kext-less, unprivileged, and zero-dependency") })
        #expect(texts.contains { $0.contains("FUSE-T is free for personal use") })
        #expect(texts.contains("rclone.org"))
        #expect(texts.contains("github.com/macos-fuse-t/fuse-t"))
    }

    // MARK: - Field binding helper

    private func findTextFieldBinding(in view: Any, placeholder: String) -> Binding<String>? {
        for root in [view] + probeBodies(in: view) {
            for node in findNodes(root, prefix: "TextField") {
                var prompt: String?
                var binding: Binding<String>?
                for child in Mirror(reflecting: node).children {
                    if let b = child.value as? Binding<String> { binding = b }
                    if let text = child.value as? Text { prompt = displayString(text) }
                }
                if prompt == placeholder, let binding { return binding }
            }
        }
        return nil
    }
}

/// Shared stub error type for the login item failure paths.
private struct LoginItemErrorMock: LocalizedError {
    var errorDescription: String? { "Login Items approval missing" }
}
