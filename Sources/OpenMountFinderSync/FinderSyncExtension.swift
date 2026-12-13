// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors

import FinderSync
import Foundation

/// The FinderSync extension: watches /Volumes and adds a "Refresh with
/// OpenMount" item to Finder's right-click menu for any folder inside a
/// mounted volume. Communicates with the main app via
/// DistributedNotificationCenter (no XPC, no App Groups, no shared
/// files: the extension is sandboxed, the main app is not, and a
/// distributed notification crosses that boundary cleanly).
/// The FinderSync framework resolves NSExtensionPrincipalClass
/// ("FinderSyncExtension") through the ObjC runtime before
/// instantiating the class; the @objc name pins the lookup.
/// Without it the class registers only under its Swift-mangled
/// name, the lookup fails, and the extension aborts in begin().
@objc(FinderSyncExtension)
class FinderSyncExtension: FIFinderSync {
    /// The distributed notification the main app observes.
    static let refreshNotification = "org.openmount.app.refreshFolder"

    override init() {
        super.init()
        // Watch all of /Volumes: every mounted drive lives there, and
        // the extension does not need to know the specific mount points
        // (the main app resolves the path to a drive).
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/Volumes")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let menu = NSMenu(title: "OpenMount")
        menu.addItem(withTitle: "Refresh with OpenMount", action: #selector(refreshFolder(_:)), keyEquivalent: "")
        return menu
    }

    @objc func refreshFolder(_ sender: Any?) {
        guard let target = FIFinderSyncController.default().targetedURL() else { return }
        Self.postRefreshNotification(path: target.path)
    }

    /// The notification hop the main app observes. Static and internal
    /// so the test harness can drive the post directly: the wiring
    /// must be covered, not inferred from the private action alone.
    static func postRefreshNotification(path: String) {
        // Tell the main app which folder to refresh. The notification
        // carries the path; the main app's observer resolves it to a
        // drive and calls refreshFolder(_:on:).
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(rawValue: Self.refreshNotification),
            object: nil,
            userInfo: ["path": path],
            deliverImmediately: true
        )
    }
}
