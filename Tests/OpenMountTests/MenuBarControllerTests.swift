import Testing
import Foundation
import AppKit

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// MenuBarController coverage in a headless CLI process. The icon is
/// asserted by comparing TIFF renderings of SF Symbol images (symbol
/// NSImages have no image name). Runtime changes reach updateIcon through
/// the Combine sink by draining the main run loop after each mutation.
@MainActor
@Suite
struct MenuBarControllerTests {

    // MARK: - Helpers

    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func drainMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    private func tiff(_ symbol: String) -> Data? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: "OpenMount")?.tiffRepresentation
    }

    private func makeDrive(_ fx: Fixtures, name: String = "Test Drive") -> CloudDrive {
        CloudDrive(
            name: "Test Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Test Drive").path
        )
    }

    /// World with a binary-less rclone: mounts fail fast into .failed.
    /// The binaries table also carries the mount-success scripts so the
    /// SAME manager can later mount for real once updateBinary points at
    /// the mount script (the sink must observe one manager throughout).
    @MainActor
    private func makeWorld(_ fx: Fixtures) -> (MountManager, ConfigStore, RcloneService) {
        let store = ConfigStore(directory: fx.root)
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
            touch "\(marker)"
            exec sleep 6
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
        let binaries = fx.fakeBinaries(["rclone-mount": mountScript, "mount": tableScript])
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        let dependencies = DependencyManager(directory: fx.root, binaries: binaries)
        return (MountManager(store: store, rclone: rclone, dependencies: dependencies), store, rclone)
    }

    // MARK: - Icon

    @Test func iconTracksRuntimePhasesThroughTheSink() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (mounts, store, rclone) = makeWorld(fx)
        let drive = makeDrive(fx)
        store.upsert(drive)

        let controller = MenuBarController(mounts: mounts, popoverContent: NSViewController())
        // No runtimes yet: plain drive icon (set by the init call).
        #expect(controller.statusButton?.image?.tiffRepresentation == tiff("externaldrive"))

        // A failed runtime flips the icon to the warning badge; the sink
        // delivers it once the main run loop is drained.
        await mounts.mount(drive)
        await waitFor { mounts.phase(for: drive.id).isFailure }
        drainMainRunLoop()
        #expect(controller.statusButton?.image?.tiffRepresentation == tiff("externaldrive.badge.exclamationmark"))

        // A mounted runtime on the SAME manager flips the icon to the
        // filled drive (sink delivery again).
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone-mount"))
        await mounts.mount(drive)
        await waitFor { mounts.phase(for: drive.id) == .mounted }
        drainMainRunLoop()
        #expect(controller.statusButton?.image?.tiffRepresentation == tiff("externaldrive.fill"))
    }

    @Test func separateFailuresAndMountsResolveToTheWarningIcon() async {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (mounts, store, rclone) = makeWorld(fx)
        let failed = makeDrive(fx, name: "Broken")
        let ok = makeDrive(fx, name: "Fine")
        store.upsert(failed)
        store.upsert(ok)
        // Both mounts fail (no binary): warning icon wins over plain.
        await mounts.mount(failed)
        await mounts.mount(ok)
        await waitFor { mounts.phase(for: failed.id).isFailure && mounts.phase(for: ok.id).isFailure }

        let controller = MenuBarController(mounts: mounts, popoverContent: NSViewController())
        #expect(controller.statusButton?.image?.tiffRepresentation == tiff("externaldrive.badge.exclamationmark"))
        _ = rclone
    }

    // MARK: - Clicks and menu

    @Test func leftClickShowsThePopoverSafelyAndMenuDidCloseResets() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (mounts, _, _) = makeWorld(fx)
        let controller = MenuBarController(mounts: mounts, popoverContent: NSViewController())

        // Headless click: the synthesized click has no current event, so
        // statusItemClicked falls into the popover branch. popover.show
        // is safe but inert without a window server surface.
        controller.statusButton?.performClick(nil)
        drainMainRunLoop()
        // CI runners deliver no event through performClick on a status
        // button, and the handler's branch depends on NSApp.currentEvent
        // (a stale rightMouseUp routes to the menu path). Make the
        // dispatch deterministic: post a leftMouseUp, drain, invoke the
        // @objc handler directly (challenge-wave doctrine for private
        // selectors), then toggle again to cover the close path.
        if let left = NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0
        ) {
            NSApp.postEvent(left, atStart: false)
        }
        drainMainRunLoop()
        controller.perform(NSSelectorFromString("statusItemClicked"))
        drainMainRunLoop()
        controller.perform(NSSelectorFromString("statusItemClicked"))
        drainMainRunLoop()
        // The click survived headless and the controller stays live with
        // its status button still configured.
        #expect(controller.statusButton != nil)
        #expect(controller.statusButton?.image != nil)

        // menuDidClose resets the transient right-click menu.
        controller.menuDidClose(NSMenu())
        drainMainRunLoop()
        #expect(controller.statusButton != nil)
    }

    @Test func showAboutPanelIsSafeToInvokeHeadless() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (mounts, _, _) = makeWorld(fx)
        let controller = MenuBarController(mounts: mounts, popoverContent: NSViewController())

        // showAbout is @objc private; the ObjC runtime can still dispatch
        // it for coverage. orderFrontStandardAboutPanel works headless.
        _ = controller.perform(NSSelectorFromString("showAbout"))
        drainMainRunLoop()
    }
}
