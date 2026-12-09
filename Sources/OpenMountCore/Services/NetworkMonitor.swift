// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import Network
import AppKit

/// Watches the network (NWPathMonitor) and sleep/wake (NSWorkspace) and
/// forwards events to the MountManager on the main actor.
///
/// The path monitor sits behind a Bool-based protocol: NWPath cannot be
/// constructed in tests, so the real monitor maps path -> online itself
/// and tests drive the Bool handler directly.
@MainActor
final class NetworkMonitor {
    var onNetworkChange: ((Bool) -> Void)?
    var onWake: (() -> Void)?

    private let monitor: PathMonitoring

    init(monitor: PathMonitoring = SystemPathMonitor()) {
        self.monitor = monitor
        monitor.setPathHandler { [weak self] online in
            Task { @MainActor [weak self] in
                self?.onNetworkChange?(online)
            }
        }
        monitor.start(queue: DispatchQueue(label: "\(Brand.logSubsystem).network"))

        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onWake?()
            }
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

    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    deinit {
        monitor.cancel()
        let center = NSWorkspace.shared.notificationCenter
        if let wakeObserver { center.removeObserver(wakeObserver) }
        if let sleepObserver { center.removeObserver(sleepObserver) }
    }
}

/// Network path boundary. The system implementation wraps NWPathMonitor
/// and reduces the path to an online Bool.
protocol PathMonitoring: AnyObject {
    func setPathHandler(_ handler: @escaping (Bool) -> Void)
    func start(queue: DispatchQueue)
    func cancel()
}

final class SystemPathMonitor: PathMonitoring {
    private let monitor = NWPathMonitor()

    func setPathHandler(_ handler: @escaping (Bool) -> Void) {
        monitor.pathUpdateHandler = { path in
            handler(path.status == .satisfied)
        }
    }

    func start(queue: DispatchQueue) {
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.cancel()
    }
}
