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

        Window("Get Started", id: "onboarding") {
            OnboardingView(dependencies: model.dependencies, mounts: model.mounts)
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // LSUIElement (bundled) / accessory policy (swift run dev mode):
        // menu bar presence without a Dock icon.
        NSApp.setActivationPolicy(.accessory)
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
