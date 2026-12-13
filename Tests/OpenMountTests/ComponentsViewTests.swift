// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import SwiftUI

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Components.swift rendering coverage: StatusDot, ProviderIcon,
/// DriveStatusText, LogSheet, ProviderCard, and LabeledRow are probed as
/// plain values (constructor-injected, no SwiftUI hierarchy).
@MainActor
@Suite
struct ComponentsViewTests {

    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func makeDrive(_ fx: Fixtures) -> CloudDrive {
        CloudDrive(
            name: "Test Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Test Drive").path
        )
    }

    /// MountManager whose rclone has no binary: every mount attempt fails
    /// fast without spawning anything.
    @MainActor
    private func makeMounts(_ fx: Fixtures) -> MountManager {
        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: fx.fakeBinaries([:])
        )
        let dependencies = DependencyManager(directory: fx.root, binaries: fx.fakeBinaries([:]))
        return MountManager(store: store, rclone: rclone, dependencies: dependencies)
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

    // MARK: - StatusDot

    @Test func statusDotRendersForEveryPhase() {
        let phases: [MountPhase] = [
            .mounted, .mounting, .unmounting, .unmounted, .failed("boom"),
        ]
        for phase in phases {
            let body = StatusDot(phase: phase).body
            #expect(ViewProbe.findAll(body, of: Circle.self).count == 1)
        }
    }

    // MARK: - ProviderIcon

    @Test func providerIconRendersTheProviderSymbol() {
        #expect(ViewProbe.imageSymbols(in: ProviderIcon(provider: .dropbox).body) == ["shippingbox"])
        for provider in ProviderKind.allCases {
            let body = ProviderIcon(provider: provider, size: 30).body
            #expect(ViewProbe.imageSymbols(in: body) == [provider.sfSymbol])
        }
    }

    // MARK: - DriveStatusText

    @Test func driveStatusTextCoversEveryPhaseAndDetail() {
        func texts(of runtime: DriveRuntime) -> [String] {
            allTexts(in: DriveStatusText(runtime: runtime).body)
        }

        #expect(texts(of: DriveRuntime()) == [UIStrings.unmounted.displayString])

        let fuseExternal = DriveRuntime(phase: .mounted, backend: .fuse, isExternal: true)
        #expect(texts(of: fuseExternal).contains(UIStrings.mounted.displayString))
        #expect(texts(of: fuseExternal).contains("· FUSE"))
        #expect(texts(of: fuseExternal).contains(UIStrings.external.displayString))

        let nfs = DriveRuntime(phase: .mounted, backend: .nfs, isExternal: false)
        #expect(texts(of: nfs).contains("· NFS"))
        #expect(!texts(of: nfs).contains(UIStrings.external.displayString))

        let noBackend = DriveRuntime(phase: .mounted, backend: nil, isExternal: false)
        #expect(texts(of: noBackend) == [UIStrings.mounted.displayString])

        #expect(texts(of: DriveRuntime(phase: .mounting)).contains(UIStrings.mounting.displayString))
        #expect(texts(of: DriveRuntime(phase: .unmounting)).contains(UIStrings.unmounting.displayString))
        #expect(texts(of: DriveRuntime(phase: .failed("auth boom"))).contains("Error: auth boom"))

        #expect(
            ViewProbe.imageSymbols(in: DriveStatusText(runtime: DriveRuntime(phase: .mounting)).body)
                .contains("arrow.triangle.2.circlepath")
        )
    }

    @Test func driveStatusTextShowsMountedWarningOnlyWhileMounted() {
        var runtime = DriveRuntime(phase: .mounted, backend: .nfs)
        runtime.lastError = "volume is busy"
        #expect(allTexts(in: DriveStatusText(runtime: runtime).body).contains("volume is busy"))

        runtime.phase = .unmounted
        #expect(!allTexts(in: DriveStatusText(runtime: runtime).body).contains("volume is busy"))
    }

    @Test func driveStatusTextShowsUploadingCountWhileMounted() {
        let uploading = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 3)
        #expect(allTexts(in: DriveStatusText(runtime: uploading).body).contains("· uploading 3"))
        let idle = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 0)
        #expect(!allTexts(in: DriveStatusText(runtime: idle).body).contains { $0.contains("uploading") })
        let unknown = DriveRuntime(phase: .mounted, backend: .nfs)
        #expect(!allTexts(in: DriveStatusText(runtime: unknown).body).contains { $0.contains("uploading") })
    }

    @Test func driveStatusTextShowsMountingElapsedTimer() {
        // The timer branch: the runtime carries mountingSince, so the
        // label renders with the elapsed counter. Label interpolation
        // renders as a key, not a verbatim Text, so we assert on the
        // pieces the view probe can reach.
        let active = DriveRuntime(phase: .mounting, mountingSince: Date().addingTimeInterval(-7))
        #expect(active.mountingSince != nil)
        #expect(allTexts(in: DriveStatusText(runtime: active).body).contains { $0.contains("Mounting") })
        let ticked = DriveRuntime(phase: .mounting, mountingSince: Date(), mountingElapsedSeconds: 12)
        #expect(allTexts(in: DriveStatusText(runtime: ticked).body).contains(UIStrings.mountingElapsed(12).displayString))
        let clamped = DriveRuntime(phase: .mounting, mountingSince: Date(), mountingElapsedSeconds: -2)
        #expect(allTexts(in: DriveStatusText(runtime: clamped).body).contains(UIStrings.mountingElapsed(0).displayString))
        let cold = DriveRuntime(phase: .mounting)
        #expect(cold.mountingSince == nil)
        #expect(allTexts(in: DriveStatusText(runtime: cold).body).contains(UIStrings.mounting.displayString))
    }

    @Test func driveStatusTextShowsPendingUploadsWhileUnmountWaits() {
        let draining = DriveRuntime(phase: .unmounting, uploadsPending: 3)
        #expect(allTexts(in: DriveStatusText(runtime: draining).body).contains("Waiting for 3 uploads ..."))
        let one = DriveRuntime(phase: .unmounting, uploadsPending: 1)
        #expect(allTexts(in: DriveStatusText(runtime: one).body).contains("Waiting for 1 upload ..."))
    }

    // MARK: - LogSheet

    @Test func logSheetRendersLogTailAndDrivesAllButtons() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let mounts = makeMounts(fx)
        let drive = makeDrive(fx)
        var runtime = DriveRuntime()
        runtime.logTail = ["ERROR : one", "ERROR : two"]

        let view = LogSheet(drive: drive, runtime: runtime, mounts: mounts)
        let body = view.body
        let texts = allTexts(in: body)
        #expect(texts.contains("rclone log - Test Drive"))
        #expect(texts.contains("ERROR : one\nERROR : two"))

        let buttons = ViewProbe.buttons(in: body)
        let copy = buttons.first { $0.labelText == UIStrings.copy.displayString }
        // Save and restore the user's clipboard around the copy test.
        let savedClipboard = NSPasteboard.general.string(forType: .string)
        copy?.tap()
        #expect(NSPasteboard.general.string(forType: .string) == "ERROR : one\nERROR : two")
        if let savedClipboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(savedClipboard, forType: .string)
        }

        // Retry with a binary-less rclone: the mount fails fast into the
        // runtime state instead of spawning anything.
        let retry = buttons.first { $0.labelText == UIStrings.retryMount.displayString }
        retry?.tap()
        await waitFor { mounts.phase(for: drive.id).isFailure }
        #expect(mounts.phase(for: drive.id).isFailure)

        let close = buttons.first { $0.labelText == UIStrings.close.displayString }
        #expect(close != nil)
        close?.tap()
    }

    // MARK: - QueueSheet

    @Test func queueSheetShowsPendingCountAndEvents() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)
        var runtime = DriveRuntime()
        runtime.uploadsPending = 3
        runtime.logTail = [
            "2026/12/11 07:30:00 NOTICE: docs/report.bin: Failed to copy: rate limited. Retrying 2/10 in 30s",
            "2026/12/11 07:31:00 ERROR : docs/other.bin: Writeback failed: context canceled",
            "2026/12/11 07:32:00 INFO  : unrelated line",
        ]

        let view = QueueSheet(drive: drive, runtime: runtime)
        let texts = allTexts(in: view.body)
        #expect(texts.contains("Uploads - Test Drive"))
        #expect(texts.contains("uploading 3"))
        #expect(texts.contains("uploads pending in the writeback queue"))
        // Event rows are deferred ForEach content; materialize them with
        // exact types (the ProviderCard pattern).
        let rows = ViewProbe.forEachRows(
            in: view.body, data: [TransferEvent].self, id: String.self, as: QueueEventRow.self
        )
        #expect(rows.count == 2)
        var rowTexts: [String] = []
        for row in rows {
            guard let rowView = row as? any View else { continue }
            rowTexts += allTexts(in: rowView.body)
        }
        #expect(rowTexts.contains("Retrying 2/10 in 30s"))
        #expect(rowTexts.contains("docs/report.bin"))
        #expect(rowTexts.contains("docs/other.bin"))
        #expect(rowTexts.contains("rate limited"))
        #expect(rowTexts.contains("context canceled"))
        // The unrelated INFO line never becomes an event row.
        #expect(!rowTexts.contains(where: { $0.contains("unrelated line") }))
        let close = ViewProbe.buttons(in: view.body).first { $0.labelText == UIStrings.close.displayString }
        #expect(close != nil)
    }

    @Test func queueSheetEmptyStateRendersBothVariants() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = makeDrive(fx)

        // No pending uploads, no events.
        var runtime = DriveRuntime()
        let idle = allTexts(in: QueueSheet(drive: drive, runtime: runtime).body)
        #expect(idle.contains(UIStrings.noUploadsPending.displayString))
        #expect(idle.contains(UIStrings.noQueueEvents.displayString))

        // Pending uploads but no events (the queue is working quietly).
        runtime.uploadsPending = 1
        let busy = allTexts(in: QueueSheet(drive: drive, runtime: runtime).body)
        #expect(busy.contains("uploading 1"))
        #expect(busy.contains("upload pending in the writeback queue"))
        // Redaction blocks a token-shaped line from becoming an event.
        runtime.logTail = ["NOTICE: f: Failed to copy: access_token=zzz"]
        let redacted = allTexts(in: QueueSheet(drive: drive, runtime: runtime).body)
        #expect(!redacted.contains("access_token"))
    }

    // MARK: - ProviderCard

    @Test func providerCardRendersSelectedAndUnselectedAndInvokesAction() {
        var tapped = false
        let view = ProviderCard(provider: .oneDrive, isSelected: true) { tapped = true }
        let texts = allTexts(in: view.body)
        #expect(texts.contains("OneDrive"))
        #expect(texts.contains("Personal and business OneDrive. Sign in with Microsoft."))
        #expect(ViewProbe.findAll(view.body, of: ProviderIcon.self).count == 1)

        let button = ViewProbe.buttons(in: view.body).first
        button?.tap()
        #expect(tapped)

        let unselected = ProviderCard(provider: .sftp, isSelected: false) {}
        #expect(allTexts(in: unselected.body).contains("SFTP"))
    }

    // MARK: - LabeledRow

    @Test func labeledRowRendersTitleContentAndOptionalFootnote() {
        let withFootnote = LabeledRow("Drive name", footnote: "Shown in Finder") {
            Text("Row Control")
        }
        let texts = allTexts(in: withFootnote.body)
        #expect(texts.contains("Drive name")) // ui-strings:allow - test-supplied input, not app copy
        #expect(texts.contains("Row Control"))
        #expect(texts.contains("Shown in Finder"))

        let withoutFootnote = LabeledRow("Service") {
            Text("gdrive")
        }
        let bare = allTexts(in: withoutFootnote.body)
        #expect(bare.contains("Service")) // ui-strings:allow - test-supplied input, not app copy
        #expect(bare.contains("gdrive"))
    }

    // MARK: - ViewProbe printf formatting

    @Test func viewProbeFormatsPrintfSpecifiersWithoutSwallowingTrailingText() {
        #expect(ViewProbe.format(key: "%dsec", arguments: ["5"]) == "5sec")
        #expect(ViewProbe.format(key: "%lldfiles", arguments: ["12"]) == "12files")
        #expect(ViewProbe.format(key: "100%% done %@!", arguments: ["ok"]) == "100% done ok!")
        #expect(ViewProbe.format(key: "%.2fGB", arguments: ["3.50"]) == "3.50GB")
        #expect(ViewProbe.format(key: "%1$@s %2$lldfiles", arguments: ["a", "2"]) == "as 2files")

        #expect(ViewProbe.textString(Text("\(Int32(5))sec")) == "5sec")
        #expect(ViewProbe.textString(Text("\(12)files")) == "12files")
        #expect(ViewProbe.textString(Text("100% done \("ok")!")) == "100% done ok!")
        #expect(ViewProbe.textString(Text("\(3.5)GB")) == "3.5GB")
    }

    // MARK: - Offline indicator

    @Test func statusDotShowsOfflineLookOnlyWhenMountedAndOffline() {
        let offlineMounted = StatusDot(phase: .mounted, connectivity: .offline)
        #expect(ViewProbe.findAll(offlineMounted.body, of: Circle.self).count == 1)
        #expect(offlineMounted.color == .orange)
        #expect(StatusDot(phase: .mounted, connectivity: .online).color == .green)
        #expect(StatusDot(phase: .mounted, connectivity: .unknown).color == .green)
        #expect(StatusDot(phase: .unmounted, connectivity: .offline).color != .orange)
    }

    @Test func driveStatusTextShowsOfflineIndicatorOnlyWhenMountedAndOffline() {
        func texts(of runtime: DriveRuntime) -> [String] {
            allTexts(in: DriveStatusText(runtime: runtime).body)
        }

        let offlineNil = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: nil, connectivity: .offline)
        #expect(texts(of: offlineNil).contains(UIStrings.offline.displayString))

        let offlineZero = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 0, connectivity: .offline)
        #expect(texts(of: offlineZero).contains(UIStrings.offline.displayString))

        let offlineOne = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 1, connectivity: .offline)
        let oneLabel = UIStrings.offlineUploadsWaiting(1).displayString
        #expect(texts(of: offlineOne).contains(oneLabel))
        #expect(oneLabel.contains("1 upload "))

        let offlineThree = DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 3, connectivity: .offline)
        let threeLabel = UIStrings.offlineUploadsWaiting(3).displayString
        #expect(texts(of: offlineThree).contains(threeLabel))
        #expect(threeLabel.contains("3 uploads "))

        let nonOffline: [DriveRuntime] = [
            DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 2, connectivity: .online),
            DriveRuntime(phase: .mounted, backend: .nfs, uploadsPending: 2, connectivity: .unknown),
            DriveRuntime(phase: .unmounted, uploadsPending: 2, connectivity: .offline),
        ]
        for runtime in nonOffline {
            #expect(!texts(of: runtime).contains { $0.contains(UIStrings.offline.displayString) })
        }
    }
}
