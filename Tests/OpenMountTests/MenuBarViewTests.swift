// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import SwiftUI

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// MenuBarView and DriveRow rendering coverage (constructor-injected,
/// probed as plain values). Dependency states are driven through real
/// DependencyManager flows against fake binaries; mount/unmount flows
/// run against fake diskutil/mount binaries in fixture temp roots.
@MainActor
@Suite
struct MenuBarViewTests {

    // MARK: - Helpers

    private func waitFor(_ timeout: TimeInterval = 60, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func isFailed(_ state: DependencyManager.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// ViewProbe.textString reports verbatim Texts (runtime strings) as
    /// ""; this helper also extracts the verbatim content so drive and
    /// provider names are assertable.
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
        ViewProbe.findAll(view, of: Text.self).map(displayString)
    }

    /// First stored closure named childLabel on the first node whose type
    /// name has nodePrefix, anywhere in the Mirror tree. Used to invoke
    /// deferred modifier closures (tap gestures, sheet content) that the
    /// hierarchy would otherwise call only on real interaction.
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

    private func makeWorld(_ fx: Fixtures, binaries: SystemBinaries? = nil) -> (
        store: ConfigStore, mounts: MountManager, dependencies: DependencyManager,
        oauth: OAuthService
    ) {
        let table = binaries ?? fx.fakeBinaries([:])
        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: table
        )
        let dependencies = DependencyManager(directory: fx.root, binaries: table)
        let mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        return (store, mounts, dependencies, OAuthService(binaries: table))
    }

    private func makeDrive(_ fx: Fixtures, name: String = "Test Drive") -> CloudDrive {
        CloudDrive(
            name: name,
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent(name).path
        )
    }

    /// rclone found with a version: refresh() resolves rcloneState to ok.
    private func okDependencies(_ fx: Fixtures) async -> DependencyManager {
        let dependencies = DependencyManager(
            directory: fx.root,
            binaries: fx.fakeBinaries(["rclone": "#!/bin/bash\necho 'rclone v1.2.3'\n"])
        )
        await dependencies.refresh()
        return dependencies
    }

    /// rclone absent: refresh() resolves rcloneState to missing.
    private func missingDependencies(_ fx: Fixtures) async -> DependencyManager {
        let dependencies = DependencyManager(directory: fx.root, binaries: fx.fakeBinaries([:]))
        await dependencies.refresh()
        return dependencies
    }

    /// Homebrew install with a brew binary that fails: setRcloneFailed
    /// turns rcloneState into .failed (a MISSING brew also lands in the
    /// failed state since the brewNotFound fix).
    private func failedDependencies(_ fx: Fixtures) async -> DependencyManager {
        let dependencies = DependencyManager(
            directory: fx.root,
            binaries: fx.fakeBinaries(["brew": "#!/bin/bash\necho 'brew: command failed' >&2\nexit 1"])
        )
        let task = Task { try? await dependencies.installRcloneViaHomebrew() }
        await waitFor { isFailed(dependencies.rcloneState) }
        await task.value
        return dependencies
    }

    private func makeRow(
        _ fx: Fixtures,
        world: (store: ConfigStore, mounts: MountManager, dependencies: DependencyManager, oauth: OAuthService),
        drive: CloudDrive,
        runtime: DriveRuntime,
        pickRefreshFolder: ((CloudDrive) -> URL?)? = nil
    ) -> DriveRow {
        DriveRow(
            drive: drive,
            runtime: runtime,
            store: world.store,
            mounts: world.mounts,
            oauth: world.oauth,
            pickRefreshFolder: pickRefreshFolder
        )
    }

    // MARK: - MenuBarView body branches

    @Test func headerRendersAndTapsWindowButtons() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: world.dependencies,
            oauth: world.oauth
        )
        let symbols = ViewProbe.imageSymbols(in: view.body)
        #expect(symbols.contains("plus"))
        #expect(symbols.contains("gearshape"))
        #expect(symbols.contains("exclamationmark.triangle.fill"))

        // The first two buttons are the header window buttons (Image
        // labels, so no text). Their openWindow calls are safe no-ops
        // outside a scene.
        let buttons = ViewProbe.buttons(in: view.body)
        #expect(buttons.count >= 2)
        buttons[0].tap()
        buttons[1].tap()
    }

    @Test func failedRcloneStateShowsErrorBanner() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await failedDependencies(fx)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("rclone problem: Install failed: brew: command failed"))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("exclamationmark.triangle"))
        // The error banner replaces the generic dependency banner.
        #expect(!texts.contains(UIStrings.rcloneNotInstalled.displayString))
    }

    @Test func missingRcloneShowsDependencyBanner() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await missingDependencies(fx)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.rcloneNotInstalled.displayString))
        let getStarted = ViewProbe.buttons(in: view.body).first { $0.labelText == UIStrings.getStarted.displayString }
        getStarted?.tap()
    }

    @Test func offlineNetworkBannerShowsWhenNetworkDown() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        world.mounts.handleNetworkChange(online: false)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: world.dependencies,
            oauth: world.oauth
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.networkOfflineBanner))
        #expect(ViewProbe.imageSymbols(in: view.body).contains("wifi.slash"))
    }

    @Test func emptyStateRendersWhenNoDrives() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await okDependencies(fx)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains(UIStrings.noDrivesYet.displayString))
        #expect(texts.contains(UIStrings.noDrivesHint.displayString))
        let add = ViewProbe.buttons(in: view.body).first { $0.labelText == UIStrings.addConnection.displayString }
        add?.tap()
    }

    @Test func driveListRendersRowsAndFooterCounts() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await okDependencies(fx)
        world.store.upsert(makeDrive(fx, name: "Drive One"))
        world.store.upsert(makeDrive(fx, name: "Drive Two"))
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        let texts = allTexts(in: view.body)
        #expect(texts.contains("0/2 mounted"))
        #expect(!texts.contains(UIStrings.noDrivesYet.displayString))

        // Eject All with nothing mounted is a no-op that completes fast.
        let eject = ViewProbe.buttons(in: view.body).first { $0.labelText == UIStrings.ejectAll.displayString }
        eject?.tap()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let settings = ViewProbe.buttons(in: view.body).first { $0.labelText == UIStrings.settings.displayString }
        settings?.tap()

        // The Quit button must exist but is never tapped here: NSApp
        // terminate would end the probe process (see coverage notes).
        #expect(ViewProbe.buttons(in: view.body).contains { $0.labelText == UIStrings.quit.displayString })
    }

    @Test func footerCountsMountedDrives() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await okDependencies(fx)
        world.store.upsert(makeDrive(fx, name: "Only Drive"))
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        #expect(allTexts(in: view.body).contains("0/1 mounted"))
    }

    @Test func driveRowContentMaterializesRowAndSeparator() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let dependencies = await okDependencies(fx)
        let first = makeDrive(fx, name: "Drive One")
        let last = makeDrive(fx, name: "Drive Two")
        world.store.upsert(first)
        world.store.upsert(last)
        let view = MenuBarView(
            store: world.store, mounts: world.mounts, dependencies: dependencies,
            oauth: world.oauth
        )
        // The ForEach content is stored deferred; materialize it through
        // the probe (invokes the row closure per drive, the way layout
        // would) and directly.
        let rows = ViewProbe.forEachRows(
            in: view.body,
            data: [CloudDrive].self,
            id: UUID.self,
            as: TupleView<(DriveRow, RowDivider)>.self
        )
        #expect(rows.count == 2)
        let direct = ViewProbe.findAll(view.driveRowContent(for: first), of: DriveRow.self).first
        #expect(direct != nil)
        #expect(ViewProbe.findAll(view.driveRowContent(for: first), of: RowDivider.self).count == 1)
        #expect(ViewProbe.findAll(view.driveRowContent(for: last), of: RowDivider.self).count == 1)

        // RowDivider's own conditional body: renders the padded divider
        // only when shown.
        let shown = ViewProbe.findAll(RowDivider(shown: true).body, of: Divider.self)
        #expect(shown.count == 1)
        #expect(ViewProbe.findAll(RowDivider(shown: false).body, of: Divider.self).isEmpty)
    }

    // MARK: - DriveRow

    @Test func driveRowRendersPlainUnmountedDrive() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())
        let texts = allTexts(in: row.body)
        #expect(texts.contains("Test Drive"))
        // DriveStatusText and ProviderIcon are custom subviews: their
        // bodies are opaque to the probe, but their VALUES sit eagerly in
        // the row tree, so probe them directly.
        #expect(allTexts(in: row.body).contains("Test Drive"))
        let statusTexts = ViewProbe.findAll(row.body, of: DriveStatusText.self)
            .flatMap { allTexts(in: $0.body) }
        #expect(statusTexts == [UIStrings.unmounted.displayString])
        let icons = ViewProbe.findAll(row.body, of: ProviderIcon.self)
        #expect(icons.count == 1)
        #expect(ViewProbe.imageSymbols(in: icons[0].body) == ["externaldrive.badge.icloud"])
        #expect(!texts.contains(UIStrings.readOnly.displayString))

        // The context menu (evaluated eagerly during render) exposes the
        // unmounted OAuth actions plus the alert content.
        let labels = ViewProbe.buttons(in: row.body).compactMap(\.labelText)
        #expect(labels.contains(UIStrings.openInFinder.displayString))
        #expect(labels.contains(UIStrings.fixSignIn.displayString))
        #expect(labels.contains(UIStrings.removeDrive.displayString))
        #expect(labels.contains(UIStrings.confirmRemoval.displayString))
        #expect(labels.contains(UIStrings.cancel.displayString))
    }

    @Test func driveRowShowsCryptReadOnlyAccountAndRemotePath() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        var drive = makeDrive(fx, name: "Vault")
        drive.crypt = CryptSettings()
        drive.readOnly = true
        drive.accountLabel = "user@example.com"
        drive.remotePath = "/Photos"
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())
        let texts = allTexts(in: row.body)
        #expect(texts.contains("Vault"))
        #expect(texts.contains(UIStrings.readOnly.displayString))
        #expect(texts.contains("user@example.com"))
        #expect(texts.contains("Photos"))
        #expect(ViewProbe.imageSymbols(in: row.body).contains("lock"))
    }

    @Test func driveRowMountedShowsCacheTextOnlyWhenEnabled() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        var runtime = DriveRuntime(phase: .mounted, backend: .nfs)
        runtime.cacheBytes = 5_242_880
        let row = makeRow(fx, world: world, drive: makeDrive(fx), runtime: runtime)
        #expect(allTexts(in: row.body).contains { $0.hasPrefix("VFS cache") && $0.contains("MB") })

        world.store.settings.showCacheUsage = false
        let textsOff = allTexts(in: row.body)
        #expect(!textsOff.contains { $0.hasPrefix("VFS cache") })

        // The tap gesture (deferred closure) opens Finder only while
        // mounted; invoking it is safe on a missing mount path.
        if let action = findClosure(in: row.body, nodePrefix: "TapGestureModifier", childLabel: "action")
            as? () -> Void {
            action()
        }
    }

    @Test func driveRowBusyPhasesShowProgressInsteadOfToggle() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        for phase in [MountPhase.mounting, .unmounting] {
            let row = makeRow(fx, world: world, drive: makeDrive(fx), runtime: DriveRuntime(phase: phase))
            let body = row.body
            #expect(ViewProbe.progressLabels(in: body).contains(""))
            #expect(ViewProbe.toggleLabels(in: body).isEmpty)
            #expect(row.mountToggle.wrappedValue == false)
        }
    }

    @Test func driveRowFailedStateShowsErrorAndLogSheetContent() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let row = makeRow(
            fx, world: world, drive: makeDrive(fx),
            runtime: DriveRuntime(phase: .failed("disk error"))
        )
        let statusTexts = ViewProbe.findAll(row.body, of: DriveStatusText.self)
            .flatMap { allTexts(in: $0.body) }
        #expect(statusTexts == ["Error: disk error"])

        let showLog = ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.showErrorLog.displayString }
        #expect(showLog != nil)
        showLog?.tap()
        #expect(allTexts(in: row.makeErrorLogSheet().body).contains("rclone log - Test Drive"))
    }

    @Test func driveRowMountedShowsUploadQueueItemAndSheetContent() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        var runtime = DriveRuntime()
        runtime.uploadsPending = 2
        runtime.logTail = [
            "2026/12/11 07:30:00 NOTICE: a.bin: Failed to copy: err. Retrying 1/10 in 5s",
        ]
        let row = makeRow(
            fx, world: world, drive: makeDrive(fx),
            runtime: DriveRuntime(
                phase: .mounted, uploadsPending: 2, logTail: runtime.logTail
            )
        )

        // The context menu carries the queue item for mounted drives.
        let queueButton = ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.showUploadQueue.displayString }
        #expect(queueButton != nil)
        queueButton?.tap()

        // The factory renders the parsed events and the pending count.
        // Event rows are deferred ForEach content; materialize with exact
        // types (the ProviderCard pattern).
        let sheet = row.makeQueueSheet()
        let texts = allTexts(in: sheet.body)
        #expect(texts.contains("Uploads - Test Drive"))
        #expect(texts.contains("uploading 2"))
        let rows = ViewProbe.forEachRows(
            in: sheet.body, data: [TransferEvent].self, id: String.self, as: QueueEventRow.self
        )
        var rowTexts: [String] = []
        for row in rows {
            guard let rowView = row as? any View else { continue }
            rowTexts += allTexts(in: rowView.body)
        }
        #expect(rowTexts.contains("Retrying 1/10 in 5s"))
        #expect(rowTexts.contains("a.bin"))

        // Unmounted rows do not offer the queue item.
        let unmountedRow = makeRow(fx, world: world, drive: makeDrive(fx), runtime: DriveRuntime())
        #expect(ViewProbe.buttons(in: unmountedRow.body).first { $0.labelText == UIStrings.showUploadQueue.displayString } == nil)
    }

    @Test func driveRowUnmountingShowsUploadQueueItem() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let row = makeRow(
            fx, world: world, drive: makeDrive(fx),
            runtime: DriveRuntime(phase: .unmounting, uploadsPending: 4)
        )
        // The drain phase is exactly when the queue view matters most.
        #expect(ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.showUploadQueue.displayString } != nil)
        #expect(allTexts(in: row.makeQueueSheet().body).contains("uploading 4"))
    }

    @Test func driveRowToggleSetDrivesTheMountFlow() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())

        // get: not mounted; set: routes through mounts.toggle, and with a
        // binary-less rclone the mount fails fast into .failed.
        #expect(row.mountToggle.wrappedValue == false)
        row.mountToggle.wrappedValue = true
        await waitFor { world.mounts.phase(for: drive.id).isFailure }
        #expect(world.mounts.phase(for: drive.id).isFailure)
    }

    @Test func driveRowFixSignInRunsReauthorize() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())
        let fix = ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.fixSignIn.displayString }
        fix?.tap()
        // reauthorize fails fast: no rclone binary to run the flow with.
        await waitFor { world.mounts.phase(for: drive.id).isFailure }
        #expect(world.mounts.phase(for: drive.id).isFailure)
    }

    @Test func driveRowMountedContextActionsRun() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let diskutil = """
        #!/bin/bash
        echo "Unmounted fine"
        """
        let binaries = fx.fakeBinaries([
            "diskutil": diskutil,
            "mount": "#!/bin/bash\nexit 0",
        ])
        let world = makeWorld(fx, binaries: binaries)
        let drive = makeDrive(fx)
        var runtime = DriveRuntime(phase: .mounted, backend: .nfs)
        runtime.pid = 4_000_001
        let row = makeRow(fx, world: world, drive: drive, runtime: runtime)

        #expect(row.mountToggle.wrappedValue == true)
        let buttons = ViewProbe.buttons(in: row.body)
        #expect(buttons.contains { $0.labelText == UIStrings.forceUnmount.displayString })
        #expect(!buttons.contains { $0.labelText == UIStrings.fixSignIn.displayString })

        buttons.first { $0.labelText == UIStrings.forceUnmount.displayString }?.tap()
        await waitFor { world.mounts.phase(for: drive.id) == .unmounted }
        #expect(world.mounts.phase(for: drive.id) == .unmounted)

        // Open in Finder on a missing path is a harmless no-op; the
        // remove button only flips local @State.
        ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.openInFinder.displayString }?.tap()
        ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.removeDrive.displayString }?.tap()
    }

    @Test func contextMenuOffersStoppingTheUploadDrainOnlyWhileUploadsArePending() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let draining = makeRow(
            fx, world: world, drive: drive,
            runtime: DriveRuntime(phase: .unmounting, uploadsPending: 3)
        )
        #expect(
            ViewProbe.buttons(in: draining.body).contains { $0.labelText == UIStrings.stopWaiting.displayString }
        )
        let plain = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime(phase: .unmounting))
        #expect(
            !ViewProbe.buttons(in: plain.body).contains { $0.labelText == UIStrings.stopWaiting.displayString }
        )
    }

    @Test func stopWaitingStaysHiddenWhileMountedEvenWithUploadsPending() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let row = makeRow(
            fx, world: world, drive: drive,
            runtime: DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 3)
        )
        // A mounted row with in-flight uploads shows the count in the
        // status line; the stop item belongs to the unmount drain only.
        #expect(
            !ViewProbe.buttons(in: row.body).contains { $0.labelText == UIStrings.stopWaiting.displayString }
        )
    }

    @Test func stopWaitingButtonFlagsTheDrainAsSkipped() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        let row = makeRow(
            fx, world: world, drive: drive,
            runtime: DriveRuntime(phase: .unmounting, uploadsPending: 3)
        )
        ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.stopWaiting.displayString }?.tap()
        #expect(world.mounts.uploadDrainSkips.contains(drive.id))
    }

    @Test func newConnectionOpenersClearTheEditingTarget() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // No drives: the empty state with its Add Connection button.
        let world = makeWorld(fx)
        let dependencies = await okDependencies(fx)
        var cleared = false
        let view = MenuBarView(
            store: world.store,
            mounts: world.mounts,
            dependencies: dependencies,
            oauth: world.oauth,
            onNewConnection: { cleared = true }
        )
        ViewProbe.buttons(in: view.body)
            .first { $0.labelText == UIStrings.addConnection.displayString }?.tap()
        #expect(cleared)
    }

    @Test func driveRowEditRequestsTheDriveAndOpensTheWizard() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        world.store.upsert(drive)

        // A recorder captures the edit request (the AppModel bus is
        // App-side; the row routes through the injected closure).
        let recorded = EditRecorder()
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())
        let rowWithEdit = DriveRow(
            drive: drive,
            runtime: DriveRuntime(),
            store: world.store,
            mounts: world.mounts,
            oauth: world.oauth,
            onEditDrive: { recorded.last = $0 }
        )
        _ = row
        let edit = ViewProbe.buttons(in: rowWithEdit.body).first { $0.labelText == UIStrings.editDrive.displayString }
        #expect(edit != nil)
        edit?.tap()
        #expect(recorded.last?.id == drive.id)
    }

    /// Records the last edit request.
    private final class EditRecorder: @unchecked Sendable {
        var last: CloudDrive?
    }

    @Test func driveRowMountedRefreshFolderActionsAndPanel() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx, name: "Refresh Drive")
        let panel = DriveRow.refreshFolderPanel(for: drive)
        #expect(panel.canChooseDirectories)
        #expect(!panel.canChooseFiles)
        #expect(!panel.allowsMultipleSelection)
        #expect(panel.directoryURL?.path == drive.mountPath)

        // When canRefreshFolders is false, tapping Refresh Folder... records
        // the re-mount guidance without opening NSOpenPanel.
        let idleWorld = makeWorld(fx)
        let idleRow = makeRow(
            fx,
            world: idleWorld,
            drive: drive,
            runtime: DriveRuntime(phase: .mounted, backend: .nfs),
            pickRefreshFolder: { _ in
                Issue.record("picker should not open when RC client is unavailable")
                return nil
            }
        )
        let idleButtons = ViewProbe.buttons(in: idleRow.body)
        #expect(idleButtons.contains { $0.labelText == UIStrings.refreshFolder.displayString })
        idleButtons.first { $0.labelText == UIStrings.refreshFolder.displayString }?.tap()
        #expect(idleWorld.mounts.phase(for: drive.id) == .unmounted)

        // Mounted drive with active RC: exercise cancel, valid refresh, and error.
        let rcloneScript = """
        #!/bin/bash
        ROOT="\(fx.root.path)"
        case "$*" in
          *version*) echo "rclone v1.66.0" ;;
          *" serve nfs "*|*" nfsmount "*)
            log=""; prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "2026/12/01 10:00:00 NOTICE : Serving remote control on http://127.0.0.1:49321/" >> "$log"
            echo "2026/12/01 10:00:00 NOTICE : NFS Server running at 127.0.0.1:5353" >> "$log"
            echo "$*" | grep -q " serve nfs " || touch "$ROOT/mounted-flag"
            _om_wait=0
            while [ $_om_wait -lt 3000 ]; do
              [ -f "$ROOT/unmounted-flag" ] && exit 0
              [ ! -d "$ROOT" ] && exit 0
              sleep 0.1
              _om_wait=$((_om_wait + 1))
            done
            ;;
        esac
        """
        let normalizedMount = RcloneService.normalizeMountPath(drive.mountPath)
        let mountScript = """
        #!/bin/bash
        [ -f "\(fx.root.path)/mounted-flag" ] && echo "omsrc: on \(normalizedMount) (nfsv4): "
        """
        let diskutilScript = """
        #!/bin/bash
        rm -f "\(fx.root.path)/mounted-flag"
        touch "\(fx.root.path)/unmounted-flag"
        echo "Unmounted \(drive.mountPath)"
        """
        let binaries = fx.fakeBinaries([
            "rclone": rcloneScript,
            "mount": mountScript,
            "diskutil": diskutilScript,
            "mount_nfs": """
        #!/bin/bash
        echo "mount_nfs $@" >> "\(fx.root.path)/mount-nfs-calls.log"
        touch "\(fx.root.path)/mounted-flag"
        exit 0
        """,
        ])
        let stubPrefix = "http://127.0.0.1:49321"
        URLProtocolStub.setResponse((200, #"{"result":{"":"OK","Sub":"OK"}}"#), for: stubPrefix + "/vfs/refresh")
        URLProtocolStub.setResponse((200, #"{"diskCache":{"bytesUsed":128}}"#), for: stubPrefix + "/vfs/stats")
        defer {
            URLProtocolStub.removeResponse(for: stubPrefix + "/vfs/refresh")
            URLProtocolStub.removeResponse(for: stubPrefix + "/vfs/stats")
        }

        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(configURL: fx.root.appendingPathComponent("rclone.conf"), binaries: binaries)
        let dependencies = DependencyManager(directory: fx.root, binaries: binaries)
        let mounts = MountManager(
            store: store,
            rclone: rclone,
            dependencies: dependencies,
            rcClientFactory: { port, creds in
                RcloneRCClient(port: port, credentials: creds, session: StubbedSession.make())
            }
        )
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))
        await mounts.mount(drive)
        #expect(mounts.phase(for: drive.id) == .mounted)
        let mountedWorld = (store: store, mounts: mounts, dependencies: dependencies, oauth: OAuthService(binaries: binaries))
        let mountedRuntime = mounts.runtime(for: drive.id)

        // 1. Cancel picker.
        let cancelRow = makeRow(fx, world: mountedWorld, drive: drive, runtime: mountedRuntime, pickRefreshFolder: { _ in nil })
        ViewProbe.buttons(in: cancelRow.body).first { $0.labelText == UIStrings.refreshFolder.displayString }?.tap()

        // 2. Pick a folder outside the drive to trigger catch -> reportRefreshFailure.
        let outside = fx.root.appendingPathComponent("Outside", isDirectory: true)
        let errRow = makeRow(fx, world: mountedWorld, drive: drive, runtime: mountedRuntime, pickRefreshFolder: { _ in outside })
        ViewProbe.buttons(in: errRow.body).first { $0.labelText == UIStrings.refreshFolder.displayString }?.tap()
        await waitFor { mounts.runtime(for: drive.id).lastError != nil }
        #expect(mounts.runtime(for: drive.id).lastError != nil)
        #expect(mounts.phase(for: drive.id) == .mounted)

        // 3. Pick subfolder inside the drive -> refresh succeeds and clears warning.
        let sub = URL(fileURLWithPath: drive.mountPath, isDirectory: true).appendingPathComponent("Sub", isDirectory: true)
        let okRow = makeRow(fx, world: mountedWorld, drive: drive, runtime: mountedRuntime, pickRefreshFolder: { _ in sub })
        ViewProbe.buttons(in: okRow.body).first { $0.labelText == UIStrings.refreshFolder.displayString }?.tap()
        await waitFor { mounts.runtime(for: drive.id).lastError == nil }
        #expect(mounts.runtime(for: drive.id).lastError == nil)
        #expect(mounts.phase(for: drive.id) == .mounted)

        await mounts.unmount(drive, force: true)
    }

    @Test func driveRowRemoveAlertSurfacesDeletionFailure() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)
        world.store.upsert(drive)
        let row = makeRow(fx, world: world, drive: drive, runtime: DriveRuntime())
        #expect(allTexts(in: row.body).contains { $0.contains("This deletes the connection settings") })

        let remove = ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.confirmRemoval.displayString }
        remove?.tap()
        // deleteDrive without an rclone binary throws; the row surfaces
        // the real reason via reportRemovalFailure.
        await waitFor { world.mounts.phase(for: drive.id).isFailure }
        #expect(world.mounts.phase(for: drive.id).isFailure)
        #expect(world.store.drives.contains { $0.id == drive.id })

        let cancel = ViewProbe.buttons(in: row.body).first { $0.labelText == UIStrings.cancel.displayString }
        cancel?.tap()
    }

    @Test func driveRowRemoveAlertMentionsSharedAccountSiblings() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let first = makeDrive(fx, name: "Drive One")
        let sibling = makeDrive(fx, name: "Drive Two")
        world.store.upsert(first)
        world.store.upsert(sibling)
        // Both drives share remote "gdrive": removing one must tell the
        // user the account's sign-in survives.
        let row = makeRow(fx, world: world, drive: first, runtime: DriveRuntime())
        let texts = allTexts(in: row.body)
        #expect(texts.contains { $0.contains("Only this drive is removed") && $0.contains("1 other drive") })
    }

    @Test func updateBannerShowsVersionAndGenericCopyAndTriggersRestart() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let bundleURL = URL(fileURLWithPath: "/Applications/OpenMount.app")
        let execURL = bundleURL.appendingPathComponent("Contents/MacOS/OpenMount")
        let initial = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 10, version: "0.6.0")
        var onDisk = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 20, version: "0.7.0")
        var restarted = false
        let appUpdate = AppUpdateMonitor(
            initial: initial,
            reader: { _, _ in onDisk },
            relauncher: { _ in },
            terminator: { restarted = true }
        )
        appUpdate.checkForReplacedBundle()

        let withVersion = MenuBarView(
            store: world.store,
            mounts: world.mounts,
            dependencies: world.dependencies,
            oauth: world.oauth,
            appUpdate: appUpdate
        )
        let versionTexts = allTexts(in: withVersion.body)
        #expect(versionTexts.contains(UIStrings.updateInstalled("0.7.0").displayString))
        let restartButton = ViewProbe.buttons(in: withVersion.body).first {
            $0.labelText == UIStrings.restart.displayString
        }
        #expect(restartButton != nil)
        restartButton?.tap()
        #expect(restarted)

        // Replaced without a readable version falls back to generic copy.
        onDisk = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 30, version: nil)
        appUpdate.checkForReplacedBundle()
        let withGeneric = MenuBarView(
            store: world.store,
            mounts: world.mounts,
            dependencies: world.dependencies,
            oauth: world.oauth,
            appUpdate: appUpdate
        )
        #expect(allTexts(in: withGeneric.body).contains(UIStrings.updateInstalledGeneric.displayString))
    }

    // MARK: - Drive row offline indicator

    @Test func driveRowShowsOfflineTextAndHelpOnlyWhenMountedAndOffline() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let drive = makeDrive(fx)

        func probe(_ runtime: DriveRuntime) -> (statusTexts: [String], helpKeys: [String]) {
            let row = makeRow(fx, world: world, drive: drive, runtime: runtime)
            let statusTexts = ViewProbe.findAll(row.body, of: DriveStatusText.self)
                .flatMap { allTexts(in: $0.body) }
            let helpKeys = ViewProbe.findAll(row.body, of: LocalizedStringKey.self)
                .map(\.displayString)
            return (statusTexts, helpKeys)
        }

        let offline = probe(DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 2, connectivity: .offline))
        #expect(offline.statusTexts.contains(UIStrings.offlineUploadsWaiting(2).displayString))
        #expect(offline.helpKeys.contains(UIStrings.offlineDriveHelp.displayString))

        let nonOffline: [DriveRuntime] = [
            DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 2, connectivity: .online),
            DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 2, connectivity: .unknown),
            DriveRuntime(phase: .unmounted, uploadsPending: 2, connectivity: .offline),
        ]
        for runtime in nonOffline {
            let probed = probe(runtime)
            #expect(!probed.statusTexts.contains { $0.contains(UIStrings.offline.displayString) })
            #expect(!probed.helpKeys.contains(UIStrings.offlineDriveHelp.displayString))
        }
    }
}
