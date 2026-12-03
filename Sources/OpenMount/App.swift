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

    /// Load configuration, detect dependencies, and adopt surviving mounts.
    func prepareMounts() async {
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
    }

    func mountAtStartup() async {
        await mounts.mountDrivesFlaggedForLogin()
        let driveCount = store.drives.count
        Log.app.info("OpenMount started (\(driveCount) drive(s) configured)")
    }
}

extension View {
    /// Injects every service object the views depend on.
    func openMountEnvironment(_ model: AppModel) -> some View {
        environmentObject(model.store)
            .environmentObject(model.mounts)
            .environmentObject(model.dependencies)
            .environmentObject(model.rclone)
            .environmentObject(model.oauth)
            .environmentObject(model.loginItem)
    }
}

@main
struct OpenMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("New Connection", id: "add-connection") {
            AddConnectionView()
                .openMountEnvironment(model)
        }
        .windowResizability(.contentSize)

        Window("OpenMount Settings", id: "settings") {
            SettingsView()
                .openMountEnvironment(model)
        }
        .windowResizability(.contentSize)

        Window("Get Started", id: "onboarding") {
            OnboardingView()
                .openMountEnvironment(model)
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminatedAsDuplicate = false
    private var showPopoverObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if activateExistingMatchingInstanceIfRunning() {
            terminatedAsDuplicate = true
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !terminatedAsDuplicate else { return }
        if let bundleID = Bundle.main.bundleIdentifier,
           let identity = AppVersionIdentity(infoDictionary: Bundle.main.infoDictionary) {
            let pid = ProcessInfo.processInfo.processIdentifier
            SingleInstanceCoordinator.saveRecord(
                RunningInstanceRecord(pid: pid, identity: identity),
                to: SingleInstanceCoordinator.instanceFileURL()
            )
            showPopoverObserver = DistributedNotificationCenter.default().addObserver(
                forName: SingleInstanceCoordinator.showPopoverNotification,
                object: SingleInstanceCoordinator.notificationObject(bundleIdentifier: bundleID, pid: pid),
                queue: .main
            ) { _ in
                Task { @MainActor in
                    AppModel.shared.menuBarController?.showPopover()
                }
            }
        }
        // LSUIElement (bundled) / accessory policy (swift run dev mode):
        // menu bar presence without a Dock icon.
        NSApp.setActivationPolicy(.accessory)
        let model = AppModel.shared
        let host = NSHostingController(rootView: MenuBarView().openMountEnvironment(model))
        model.menuBarController = MenuBarController(mounts: model.mounts, popoverContent: host)
        let startup = Task { await model.prepareMounts() }
        if Bundle.main.object(forInfoDictionaryKey: "NSServices") != nil {
            NSApp.servicesProvider = FinderRefreshService(mounts: model.mounts, startup: startup)
            NSUpdateDynamicServices()
        }
        Task {
            await startup.value
            await model.mountAtStartup()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !terminatedAsDuplicate else { return false }
        AppModel.shared.menuBarController?.showPopover()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminatedAsDuplicate else { return .terminateNow }
        let model = AppModel.shared
        guard model.store.settings.unmountAllOnQuit else { return .terminateNow }
        let anyMounted = model.store.drives.contains { model.mounts.phase(for: $0.id) == .mounted }
        guard anyMounted else { return .terminateNow }
        Task {
            let ejected = await model.mounts.ejectAll()
            sender.reply(toApplicationShouldTerminate: ejected)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let showPopoverObserver {
            DistributedNotificationCenter.default().removeObserver(showPopoverObserver)
            self.showPopoverObserver = nil
        }
        guard !terminatedAsDuplicate else { return }
        SingleInstanceCoordinator.removeRecordIfOwned(
            pid: ProcessInfo.processInfo.processIdentifier,
            at: SingleInstanceCoordinator.instanceFileURL()
        )
    }

    private func activateExistingMatchingInstanceIfRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let myIdentity = AppVersionIdentity(infoDictionary: Bundle.main.infoDictionary) else {
            return false
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let recorded = SingleInstanceCoordinator.loadRecord(from: SingleInstanceCoordinator.instanceFileURL())
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        for app in running where app.processIdentifier != myPID && !app.isTerminated {
            let candidateIdentity = app.bundleURL.flatMap {
                AppVersionIdentity(infoDictionary: Bundle(url: $0)?.infoDictionary)
            }
            guard SingleInstanceCoordinator.matches(
                current: myIdentity,
                candidatePID: app.processIdentifier,
                candidateBundleIdentity: candidateIdentity,
                recorded: recorded
            ) else { continue }
            DistributedNotificationCenter.default().postNotificationName(
                SingleInstanceCoordinator.showPopoverNotification,
                object: SingleInstanceCoordinator.notificationObject(
                    bundleIdentifier: bundleID,
                    pid: app.processIdentifier
                ),
                userInfo: nil,
                deliverImmediately: true
            )
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return true
        }
        return false
    }
}
