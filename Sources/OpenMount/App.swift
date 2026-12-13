// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI
import Combine
import AppKit

/// Composition root: builds the service graph once and wires the
/// dependencies together (binary resolution, network events, wake handling).
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let store: ConfigStore
    let dependencies: DependencyManager
    let rclone: RcloneService
    let oauth: OAuthService
    let mounts: MountManager
    let loginItem: LoginItemManager
    let network: NetworkMonitor
    let appUpdate: AppUpdateMonitor

    private var cancellables: [AnyCancellable] = []

    var menuBarController: MenuBarController?

    /// The drive being edited in the wizard (nil = create mode). Set by
    /// a drive row's Edit action right before opening the window.
    @Published var editingDrive: CloudDrive?

    private init() {
        store = ConfigStore()
        dependencies = DependencyManager()
        rclone = RcloneService()
        oauth = OAuthService()
        mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        loginItem = LoginItemManager()
        network = NetworkMonitor()
        appUpdate = AppUpdateMonitor(
            initial: AppBundleSnapshot.fromBundle(.main),
            relauncher: { try AppUpdateMonitor.launchAfterExit(bundleURL: $0) },
            terminator: { NSApp.terminate(nil) }
        )

        network.onNetworkChange = { [weak mounts] online in
            mounts?.handleNetworkChange(online: online)
        }
        network.onWake = { [weak mounts, weak appUpdate] in
            appUpdate?.checkForReplacedBundle()
            Task { await mounts?.handleWake() }
        }

        // Keep the RcloneService's binary pointer in sync with detection.
        dependencies.$rcloneState
            .receive(on: RunLoop.main)
            .removeDuplicates()
            .sink { [weak rclone, weak dependencies] _ in
                guard let rclone, let dependencies else { return }
                let url = dependencies.rcloneURL
                Task { @MainActor in
                    await rclone.updateBinary(url)
                }
            }
            .store(in: &cancellables)
    }

    /// Runs once at launch (and at login via the login item):
    /// load config -> detect dependencies -> adopt surviving mounts ->
    /// sweep orphans left by earlier sessions -> mount drives flagged
    /// for login.
    func startup() async {
        store.load()
        await dependencies.refresh(preferredRclonePath: store.settings.preferredRclonePath)
        await rclone.updateBinary(dependencies.rcloneURL)
        // Clear `rclone authorize` processes orphaned by a previous app
        // session before the user tries to sign in again: they hold the
        // fixed OAuth redirect port (53682) and block every new sign-in.
        if let binary = rclone.binaryURL {
            await oauth.clearOrphanedSignIns(binaryPath: binary.path)
        }
        loginItem.refresh()
        await mounts.reconcileAtLaunch()
        // Retire rclone processes orphaned by earlier sessions (the
        // v0.6.0-era leak class; the health check now reaps its own,
        // but what already leaked needs this one startup pass) AFTER
        // reconcile adopts the surviving mounts (the sweep never
        // touches a drive that is mounted, mounting, or owned) and
        // BEFORE login mounts spawn their new servers.
        await mounts.sweepOrphanedHelpers()
        await mounts.mountDrivesFlaggedForLogin()
        let driveCount = store.drives.count
        Log.app.info("\(Brand.appName) started (\(driveCount) drive(s) configured)") // ui-strings:allow - log line, not user-facing
    }
}

@main
struct OpenMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    /// Observed so the add-connection window re-renders when the editing
    /// target changes (a plain let never re-evaluates the scene content,
    /// leaving the wizard stuck on whatever state it was built with).
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window(UIStrings.newConnectionWindowTitle, id: "add-connection") {
            AddConnectionView(
                store: model.store,
                mounts: model.mounts,
                rclone: model.rclone,
                oauth: model.oauth,
                dependencies: model.dependencies,
                editingTarget: model.editingDrive
            )
            // Fresh wizard state per target: an already-open window keeps
            // its old @State across re-renders, so init-time edit seeding
            // is silently discarded unless the view identity changes.
            // nil = create mode, a drive id = edit mode for that drive.
            .id(model.editingDrive?.id)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(UIStrings.settingsWindowTitle, id: "settings") {
            SettingsView(
                store: model.store,
                dependencies: model.dependencies,
                mounts: model.mounts,
                loginItem: model.loginItem,
                rclone: model.rclone
            )
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(UIStrings.onboardingWindowTitle, id: "onboarding") {
            OnboardingView(dependencies: model.dependencies, mounts: model.mounts)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // LSUIElement (bundled) / accessory policy (swift run dev mode):
        // menu bar presence without a Dock icon.
        NSApp.setActivationPolicy(.accessory)

        // Multi-display positioning: SwiftUI opens windows on the main
        // display at cascade origins; on a multi-monitor setup the user
        // clicks the menu bar icon on whichever display they work on.
        // Center each utility window on the display under the mouse when
        // it first becomes key (once per open - later moves are the
        // user's).
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            // The observer delivers on queue: .main (guaranteed above);
            // assumeIsolated matches that runtime guarantee to the type
            // checker so the Sendable closure can touch MainActor state.
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow,
                      Self.utilityWindowTitles.contains(window.title) else { return }
                // Follow the active Space (multi-display with separate
                // Spaces): without this the window stays on the Space it
                // was restored to. Applied on EVERY open - openWindow on
                // an existing window otherwise leaves it wherever it was
                // (the "click + and nothing appears" bug).
                window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
                // Bring it to the user: if the window is not visible on
                // the screen under the mouse (off-screen or on the other
                // display), move it there. Visible-on-this-screen = the
                // user's own placement is respected.
                let mouse = NSEvent.mouseLocation
                if let mouseScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
                   !window.frame.intersects(mouseScreen.visibleFrame) {
                    Self.centerOnScreen(window, mouseScreen)
                }
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        let model = AppModel.shared
        let host = NSHostingController(rootView: MenuBarView(
            store: model.store,
            mounts: model.mounts,
            dependencies: model.dependencies,
            oauth: model.oauth,
            appUpdate: model.appUpdate,
            onEditDrive: { drive in model.editingDrive = drive },
            onNewConnection: { model.editingDrive = nil }
        ))
        model.menuBarController = MenuBarController(
            mounts: model.mounts,
            popoverContent: host,
            onPopoverWillOpen: { model.appUpdate.checkForReplacedBundle() }
        )
        Task {
            if Bundle.main.bundleURL.pathExtension == "app" {
                await AppInstanceHandoff.terminateOtherInstances(
                    siblings: NSRunningApplication.runningApplications(withBundleIdentifier: Brand.bundleIdentifier),
                    currentPID: ProcessInfo.processInfo.processIdentifier
                )
            }
            await model.startup()
        }
    }

    /// Titles of the app's SwiftUI utility scenes.
    private static let utilityWindowTitles = [
        UIStrings.newConnectionWindowTitle, UIStrings.settingsWindowTitle, UIStrings.onboardingWindowTitle,
    ]

    /// Centers a window on a screen's visible frame.
    private static func centerOnScreen(_ window: NSWindow, _ screen: NSScreen) {
        let frame = screen.visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2
        ))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let model = AppModel.shared
        model.appUpdate.checkForReplacedBundle()
        if model.appUpdate.installedUpdateVersion != nil {
            model.appUpdate.restartToApplyUpdate()
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        if model.appUpdate.isRestartingForUpdate { return .terminateNow }
        guard model.store.settings.unmountAllOnQuit else { return .terminateNow }
        let anyActive = model.store.drives.contains {
            model.mounts.phase(for: $0.id) == .mounted
                || model.mounts.phase(for: $0.id) == .unmounting
        }
        guard anyActive else { return .terminateNow }
        Task {
            await model.mounts.ejectAll(drainDeadline: TimeInterval(Brand.quitDrainDeadlineSeconds))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
