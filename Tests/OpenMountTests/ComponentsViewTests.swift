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

        #expect(texts(of: DriveRuntime()) == ["Unmounted"])

        let fuseExternal = DriveRuntime(phase: .mounted, backend: .fuse, isExternal: true)
        #expect(texts(of: fuseExternal).contains("Mounted"))
        #expect(texts(of: fuseExternal).contains("· FUSE"))
        #expect(texts(of: fuseExternal).contains("· external"))

        let nfs = DriveRuntime(phase: .mounted, backend: .nfs, isExternal: false)
        #expect(texts(of: nfs).contains("· NFS"))
        #expect(!texts(of: nfs).contains("· external"))

        let noBackend = DriveRuntime(phase: .mounted, backend: nil, isExternal: false)
        #expect(texts(of: noBackend) == ["Mounted"])

        #expect(texts(of: DriveRuntime(phase: .mounting)).contains("Mounting ..."))
        #expect(texts(of: DriveRuntime(phase: .unmounting)).contains("Unmounting ..."))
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
        let cold = DriveRuntime(phase: .mounting)
        #expect(cold.mountingSince == nil)
        #expect(allTexts(in: DriveStatusText(runtime: cold).body).contains("Mounting ..."))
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
        let copy = buttons.first { $0.labelText == "Copy" }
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
        let retry = buttons.first { $0.labelText == "Retry Mount" }
        retry?.tap()
        await waitFor { mounts.phase(for: drive.id).isFailure }
        #expect(mounts.phase(for: drive.id).isFailure)

        let close = buttons.first { $0.labelText == "Close" }
        #expect(close != nil)
        close?.tap()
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
        #expect(texts.contains("Drive name"))
        #expect(texts.contains("Row Control"))
        #expect(texts.contains("Shown in Finder"))

        let withoutFootnote = LabeledRow("Service") {
            Text("gdrive")
        }
        let bare = allTexts(in: withoutFootnote.body)
        #expect(bare.contains("Service"))
        #expect(bare.contains("gdrive"))
    }
}
