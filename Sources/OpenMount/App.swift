import SwiftUI
import Combine
import AppKit

/// Composition root: builds the service graph once and wires the
/// dependencies together (binary resolution, network events, wake handling).
@MainActor
final class AppModel {
    static let shared = AppModel()

    let store: ConfigStore
    let dependencies: DependencyManager
    let rclone: RcloneService
    let oauth: OAuthService
    let mounts: MountManager
    let loginItem: LoginItemManager
    let network: NetworkMonitor

    private var cancellables: [AnyCancellable] = []

    var menuBarController: MenuBarController?

    private init() {
        store = ConfigStore()
        dependencies = DependencyManager()
        rclone = RcloneService()
        oauth = OAuthService()
        mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        loginItem = LoginItemManager()
        network = NetworkMonitor()

        network.onNetworkChange = { [weak mounts] online in
            mounts?.handleNetworkChange(online: online)
        }
        network.onWake = { [weak mounts] in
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
    /// mount drives flagged for login.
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
        await mounts.mountDrivesFlaggedForLogin()
        let driveCount = store.drives.count
        Log.app.info("OpenMount started (\(driveCount) drive(s) configured)")
    }
}

@main
struct OpenMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("New Connection", id: "add-connection") {
            AddConnectionView(
                store: model.store,
                mounts: model.mounts,
                rclone: model.rclone,
                oauth: model.oauth,
                dependencies: model.dependencies
            )
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("OpenMount Settings", id: "settings") {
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

        Window("Get Started", id: "onboarding") {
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
        positionedWindows = []
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow,
                  let titles = Self.utilityWindowTitles.first(where: { $0.contains(window.title) }) else { return }
            _ = titles
            guard let self, !self.positionedWindows.contains(ObjectIdentifier(window)) else { return }
            self.positionedWindows.append(ObjectIdentifier(window))
            // Follow the active Space (multi-display with separate
            // Spaces): without this the window stays on the Space it was
            // restored to - the "opens on the wrong display / nowhere"
            // bug - and never surfaces on the display the user is on.
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            Self.centerOnMouseScreen(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        let model = AppModel.shared
        let host = NSHostingController(rootView: MenuBarView(
            store: model.store,
            mounts: model.mounts,
            dependencies: model.dependencies,
            oauth: model.oauth
        ))
        model.menuBarController = MenuBarController(mounts: model.mounts, popoverContent: host)
        Task { await model.startup() }
    }

    private var positionedWindows: [ObjectIdentifier] = []

    /// Titles of the app's SwiftUI utility scenes.
    private static let utilityWindowTitles = [
        ["New Connection", "OpenMount Settings", "Get Started"],
    ]

    /// Centers a window on the display that currently holds the mouse
    /// (the display the user acted from); falls back to the main screen.
    private static func centerOnMouseScreen(_ window: NSWindow) {
        let location = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) }
            ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let size = window.frame.size
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2
        )
        window.setFrameOrigin(origin)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.store.settings.unmountAllOnQuit else { return .terminateNow }
        let anyMounted = model.store.drives.contains { model.mounts.phase(for: $0.id) == .mounted }
        guard anyMounted else { return .terminateNow }
        Task {
            await model.mounts.ejectAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
