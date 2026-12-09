// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import AppKit
import SwiftUI
import ServiceManagement
import ObjectiveC.runtime

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Exclusion-challenge suite: every test here exists to retire a line
/// range from scripts/coverage-exclusions.txt by executing the excluded
/// lines for real through a probe-verified mechanism:
/// - method swizzles with typed @objc replacements (NSOpenPanel.runModal,
///   SMAppService register/unregister),
/// - an NSApplicationDelegate that cancels termination (NSApp.terminate
///   consults applicationShouldTerminate and returns on .terminateCancel),
/// - an out-of-range SMAppService.Status forge (NS_ENUM imports accept
///   raw values outside the known cases; the switch lands in
///   @unknown default - exactly what a future SDK case does),
/// - replaying LogFileTail's stored readability handler after stop(),
/// - NSWorkspace.shared.open on a nonexistent path (silent no-op, same
///   guarantee as MountManagerTests.openInFinderToleratesAMissingPath).
/// Every swizzle is restored in a defer; the armed states are consumed
/// synchronously inside one MainActor turn so parallel suites never see
/// them (Swift Testing serializes MainActor code between suspensions and
/// these tests have none).
@MainActor
@Suite(.serialized)
struct ExclusionChallengeTests {

    // MARK: - Probe helpers (suite-local copies; see SettingsViewTests)

    private func findNodes(_ value: Any, prefix: String) -> [Any] {
        var results: [Any] = []
        let typeName = String(describing: type(of: value))
        if typeName.hasPrefix(prefix) { results.append(value) }
        for child in Mirror(reflecting: value).children {
            results += findNodes(child.value, prefix: prefix)
        }
        return results
    }

    private func allTexts(in view: Any) -> [String] {
        ViewProbe.findAll(view, of: Text.self).map(ViewProbe.textString)
    }

    private func probeButtons(in view: Any) -> [ViewProbe.ProbedButton] {
        var results: [ViewProbe.ProbedButton] = []
        for node in findNodes(view, prefix: "Button<") {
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
        return results
    }

    private func makeWorld(_ fx: Fixtures) -> (
        store: ConfigStore, mounts: MountManager, rclone: RcloneService,
        oauth: OAuthService, dependencies: DependencyManager
    ) {
        let table = fx.fakeBinaries([:])
        let store = ConfigStore(directory: fx.root)
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: table
        )
        let dependencies = DependencyManager(directory: fx.root, binaries: table)
        let mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        return (store, mounts, rclone, OAuthService(binaries: table), dependencies)
    }

    // MARK: - AddConnectionView.runKeyFilePanel (623-627)

    private final class PanelRunModalBox: NSObject {
        nonisolated(unsafe) static var response = NSApplication.ModalResponse.cancel
        nonisolated(unsafe) static var calls = 0

        @objc func probeRunModal() -> Int {
            PanelRunModalBox.calls += 1
            return PanelRunModalBox.response.rawValue
        }
    }

    @Test func runKeyFilePanelBothResponsesThroughASwizzledModal() {
        let sel = #selector(NSSavePanel.runModal)
        guard let original = class_getInstanceMethod(NSOpenPanel.self, sel),
              let box = class_getInstanceMethod(PanelRunModalBox.self, #selector(PanelRunModalBox.probeRunModal)) else {
            Issue.record("runModal method lookup failed")
            return
        }
        method_exchangeImplementations(original, box)
        defer { method_exchangeImplementations(original, box) }

        PanelRunModalBox.calls = 0
        PanelRunModalBox.response = .OK
        let okResult = AddConnectionView.runKeyFilePanel()
        PanelRunModalBox.response = .cancel
        let cancelResult = AddConnectionView.runKeyFilePanel()

        #expect(PanelRunModalBox.calls == 2)
        // A fresh panel carries no URL: both branches return nil, and the
        // guard/return mechanics of runKeyFilePanel executed for real.
        #expect(okResult == nil)
        #expect(cancelResult == nil)
    }

    @Test func runRefreshFolderPanelBothResponsesThroughASwizzledModal() {
        let sel = #selector(NSSavePanel.runModal)
        guard let original = class_getInstanceMethod(NSOpenPanel.self, sel),
              let box = class_getInstanceMethod(PanelRunModalBox.self, #selector(PanelRunModalBox.probeRunModal)) else {
            Issue.record("runModal method lookup failed")
            return
        }
        method_exchangeImplementations(original, box)
        defer { method_exchangeImplementations(original, box) }

        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = CloudDrive(
            name: "Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Drive").path
        )
        PanelRunModalBox.calls = 0
        PanelRunModalBox.response = .OK
        let okResult = DriveRow.runRefreshFolderPanel(for: drive)
        PanelRunModalBox.response = .cancel
        let cancelResult = DriveRow.runRefreshFolderPanel(for: drive)

        #expect(PanelRunModalBox.calls == 2)
        #expect(okResult == nil)
        #expect(cancelResult == nil)
    }

    // MARK: - CacheSettingsTab Finder button (SettingsView 331-332)

    @Test func cacheFinderButtonTapsWithoutLaunchingFinder() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let view = CacheSettingsTab(store: world.store, mounts: world.mounts, legacyCacheRoot: fx.root)

        // store.directory/cache does not exist in a fresh fixture, so
        // NSWorkspace.shared.open is a silent no-op (never launches
        // Finder) - the same guarantee openInFinderToleratesAMissingPath
        // relies on.
        let cacheDir = world.store.directory.appendingPathComponent("cache", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: cacheDir.path))

        let button = probeButtons(in: view.body).first { $0.labelText == "Open cache folder in Finder" }
        #expect(button != nil)
        button?.tap()

        #expect(!FileManager.default.fileExists(atPath: cacheDir.path))
    }

    // MARK: - Quit actions (MenuBarView 171-172, MenuBarController 100-102)

    /// NSApplication.terminate consults the delegate first; a
    /// .terminateCancel reply makes terminate RETURN instead of exiting
    /// (spike-verified in a bare CLI process).
    private final class TerminateRecordingDelegate: NSObject, NSApplicationDelegate {
        var calls = 0
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            calls += 1
            return .terminateCancel
        }
    }

    @Test func quitButtonsRunUnderACancelTerminationDelegate() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)

        let delegate = TerminateRecordingDelegate()
        let previousDelegate = NSApp.delegate
        NSApp.delegate = delegate
        defer { NSApp.delegate = previousDelegate }

        // MenuBarView's footer Quit button.
        let view = MenuBarView(store: world.store, mounts: world.mounts, dependencies: world.dependencies, oauth: world.oauth)
        let quit = probeButtons(in: view.body).first { $0.labelText == "Quit" }
        #expect(quit != nil)
        quit?.tap()
        #expect(delegate.calls == 1)

        // MenuBarController's @objc quit action (private, so ObjC dispatch).
        let controller = MenuBarController(mounts: world.mounts, popoverContent: NSViewController())
        _ = controller.perform(NSSelectorFromString("quit"))
        #expect(delegate.calls == 2)
    }

    // MARK: - Right-click branch + showMenu body (MenuBarController 64, 78-89)
    // CHALLENGE FAILED (2026-12-05, spike-verified twice): a one-shot
    // NSApplication.currentEvent getter swizzle feeding a synthesized
    // rightMouseUp into statusItemClicked DID enter the showMenu branch
    // (the one-shot consumer observed it), but showMenu attaches itself
    // to statusItem.menu and its trailing performClick then opens a real
    // NSMenu tracking session that a headless process cannot service:
    // across two runs the suite either wedged the main actor forever or
    // exited mid-run through the menu's target/action chain (the Quit
    // item fires NSApp.terminate). The branch is entered, never safely
    // completed - both ranges stay excluded.

    // MARK: - performClose-on-shown (MenuBarController 72)

    @Test func performCloseRunsWhenThePopoverFakesShown() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let world = makeWorld(fx)
        let controller = MenuBarController(mounts: world.mounts, popoverContent: NSViewController())

        guard let popover = Mirror(reflecting: controller).children
            .first(where: { $0.label == "popover" })?.value as? NSPopover else {
            Issue.record("popover not reachable via Mirror")
            return
        }
        // The shown bit lives in the _flags bitfield (AppKit arm64, probe
        // 2026-12-05: animates b0 ... shown b4). The offset is resolved at
        // runtime so a layout shift fails the test instead of corrupting
        // an adjacent field.
        var count: UInt32 = 0
        var flagsOffset = -1
        if let ivars = class_copyIvarList(NSPopover.self, &count) {
            for i in 0..<Int(count) where String(cString: ivar_getName(ivars[i])!) == "_flags" {
                flagsOffset = ivar_getOffset(ivars[i])
            }
        }
        guard flagsOffset >= 0 else {
            Issue.record("_flags ivar not found on NSPopover")
            return
        }
        #expect(!popover.isShown)
        let flags = Unmanaged.passUnretained(popover).toOpaque()
            .advanced(by: flagsOffset).assumingMemoryBound(to: UInt32.self)
        flags.pointee |= (1 << 4)
        defer { flags.pointee &= ~(1 << 4) }
        #expect(popover.isShown)

        // Left-click path: togglePopover now takes the performClose arm.
        _ = controller.perform(NSSelectorFromString("statusItemClicked"))
        #expect(controller.statusButton != nil)
    }

    // MARK: - @unknown default (LoginItemManager 52)

    private final class UnknownStatusService: LoginItemManaging {
        let status: SMAppService.Status
        init(_ status: SMAppService.Status) { self.status = status }
        func currentStatus() -> SMAppService.Status { status }
        func register() async throws {}
        func unregister() async throws {}
    }

    @Test func forgedUnknownStatusHitsTheUnknownDefault() {
        // NS_ENUM imports accept raw values outside the known cases; the
        // forged value dispatches exactly like a future SDK case would.
        guard let forged = SMAppService.Status(rawValue: 999) else {
            Issue.record("rawValue forge rejected")
            return
        }
        #expect(LoginItemManager.describe(forged) == "Unknown")

        let manager = LoginItemManager(service: UnknownStatusService(forged))
        manager.refresh()
        #expect(!manager.enabled)
        #expect(manager.statusDescription == "Unknown")
    }

    // MARK: - SystemLoginItemService register/unregister (71-77)

    private final class SystemCallBox: NSObject {
        nonisolated(unsafe) static var registerCalls = 0
        nonisolated(unsafe) static var unregisterSyncCalls = 0
        nonisolated(unsafe) static var unregisterAsyncCalls = 0

        @objc func probeRegisterAndReturnError(_ error: NSErrorPointer) -> Bool {
            SystemCallBox.registerCalls += 1
            return true
        }

        @objc func probeUnregisterAndReturnError(_ error: NSErrorPointer) -> Bool {
            SystemCallBox.unregisterSyncCalls += 1
            return true
        }

        @objc func probeUnregisterWithCompletionHandler(_ handler: (@Sendable (Error?) -> Void)?) {
            SystemCallBox.unregisterAsyncCalls += 1
            handler?(nil)
        }
    }

    @Test func systemLoginItemRegisterUnregisterRunThroughSwizzledSystemCalls() async throws {
        // The real SMAppService-backed lines execute, but every system
        // entry point is intercepted, so no login item is ever mutated.
        // register has only the sync+error variant in the runtime;
        // unregister has both variants and either may back the Swift
        // async wrapper, so both are stubbed.
        let swaps: [(Selector, Selector)] = [
            (NSSelectorFromString("registerAndReturnError:"),
             #selector(SystemCallBox.probeRegisterAndReturnError)),
            (NSSelectorFromString("unregisterAndReturnError:"),
             #selector(SystemCallBox.probeUnregisterAndReturnError)),
            (NSSelectorFromString("unregisterWithCompletionHandler:"),
             #selector(SystemCallBox.probeUnregisterWithCompletionHandler)),
        ]
        var installed: [(Method, Method)] = []
        for (originalSel, boxSel) in swaps {
            guard let original = class_getInstanceMethod(SMAppService.self, originalSel),
                  let box = class_getInstanceMethod(SystemCallBox.self, boxSel) else {
                Issue.record("SMAppService selector missing: \(originalSel)")
                return
            }
            method_exchangeImplementations(original, box)
            installed.append((original, box))
        }
        defer {
            for (original, box) in installed.reversed() {
                method_exchangeImplementations(original, box)
            }
        }

        SystemCallBox.registerCalls = 0
        SystemCallBox.unregisterSyncCalls = 0
        SystemCallBox.unregisterAsyncCalls = 0
        let service = SystemLoginItemService()
        try await service.register()
        try await service.unregister()

        #expect(SystemCallBox.registerCalls == 1)
        #expect(SystemCallBox.unregisterSyncCalls + SystemCallBox.unregisterAsyncCalls == 1)
    }

    // MARK: - LogFileTail stopped-flag guard (Shell 281-282)

    @Test func logFileTailLateCallbackRunsTheStoppedGuard() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let url = fx.root.appendingPathComponent("late.log")
        try "line one\n".write(to: url, atomically: true, encoding: .utf8)
        let tail = try LogFileTail(url: url) { _ in }

        guard let handle = Mirror(reflecting: tail).children
            .first(where: { $0.label == "handle" })?.value as? FileHandle else {
            Issue.record("handle not reachable via Mirror")
            return
        }
        guard let lateCallback = handle.readabilityHandler else {
            Issue.record("readability handler not retrievable before stop")
            return
        }
        tail.stop()
        // Replay the in-flight window deterministically: a callback that
        // was delivered before stop() nilled the handler but reaches the
        // lock after stopped flipped - the exact state the stopped guard
        // exists for. The handler returns early without touching the
        // (now closed) file descriptor.
        lateCallback(handle)
        tail.stop() // still idempotent
    }

    // MARK: - Stress attempts (coverage-evidence probes)

    @Test func processWaiterLateExitFastPathStress() async throws {
        // Shell.swift:84 stays excluded (2026-12-05 challenge verdict):
        // this stress DID land the line in 3 consecutive instrumented
        // runs but missed on the 4th, proving a high-but-sub-1 hit
        // probability that the 100% gate cannot absorb. The stress stays
        // because it raises the per-run hit rate and every iteration
        // asserts true waiter behavior.
        for _ in 0..<400 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/echo")
            process.arguments = ["waiter-stress"]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let waiter = ProcessWaiter()
            waiter.attach(process)
            async let first = waiter.exitStatus()
            async let second = waiter.exitStatus()
            async let third = waiter.exitStatus()
            let statuses = await [first, second, third]
            #expect(statuses.allSatisfy { $0 == 0 })
        }
    }

    @Test func runWithoutTimeoutRegionStress() async throws {
        // LOAD-BEARING for the coverage gate: the Shell.swift:195
        // exclusion was retired on 2026-12-05. The single execution from
        // ShellMoreTests intermittently loses its profile counter (~1
        // run in 8); thirty increments are robust (covered in 3 of 3
        // instrumented runs since). If a run ever reports 195 uncovered
        // again, re-add the exclusion with the anomaly note.
        for i in 0..<30 {
            let outcome = try await Shell.run("/bin/echo", ["no-timeout-stress-\(i)"], timeout: nil)
            #expect(outcome.succeeded)
        }
    }
}
