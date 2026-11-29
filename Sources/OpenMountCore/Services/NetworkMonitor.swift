import Foundation
import Network
import AppKit

/// Watches the network (NWPathMonitor) and sleep/wake (NSWorkspace) and
/// forwards events to the MountManager on the main actor.
@MainActor
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    var onNetworkChange: ((Bool) -> Void)?
    var onWake: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.onNetworkChange?(online)
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.openmount.network"))

        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onWake?() }
        }
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { _ in
            // Nothing to do on sleep: rclone buffers and retries internally;
            // the wake handler re-validates every mount. Unmounting on sleep
            // would be the wrong default (drives would vanish mid-use).
        }
    }

    deinit {
        monitor.cancel()
        let center = NSWorkspace.shared.notificationCenter
        if let wakeObserver { center.removeObserver(wakeObserver) }
        if let sleepObserver { center.removeObserver(sleepObserver) }
    }
}
