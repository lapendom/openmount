// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import FinderSync
import Foundation
import Testing
#if canImport(OpenMountFinderSync)
@testable import OpenMountFinderSync
#endif

/// Locks the FinderSync extension's runtime wiring contract.
///
/// The appex Info.plist names the principal class as
/// "FinderSyncExtension"; at load time the FinderSync framework
/// resolves that exact string through the Objective-C runtime
/// before instantiating the class. A Swift class without an
/// @objc(...) attribute is only visible under its mangled name,
/// the lookup fails, and -[FIFinderSyncExtension begin] aborts
/// the freshly launched extension. That was one of the three
/// stacked v0.6.0 defects (the extension never loaded at all),
/// and it shipped invisible precisely because this source sat
/// outside the test harness. This suite pins the lookup, the
/// menu, and the notification hop so none of it can regress
/// silently again.
struct FinderSyncExtensionTests {

    // MARK: Principal class

    @Test func principalClassIsVisibleToObjCRuntimeUnderItsPlistName() {
        #expect(NSClassFromString("FinderSyncExtension") != nil)
    }

    @Test func principalClassSubclassesFinderSync() {
        guard let cls = NSClassFromString("FinderSyncExtension") else {
            Issue.record("principal class missing; the plist lookup aborts the extension")
            return
        }
        #expect(cls is FIFinderSync.Type)
    }

    // MARK: Menu

    @Test func menuCarriesExactlyTheRefreshItem() {
        let finderSync = FinderSyncExtension()
        let menu = finderSync.menu(for: .contextualMenuForItems)
        #expect(menu.items.count == 1)
        #expect(menu.items.first?.title == "Refresh with OpenMount")
    }

    // MARK: The notification hop

    @Test func refreshNotificationMatchesTheNameTheAppObserves() {
        // MountManager's observer registers the literal below (see the
        // DistributedNotificationCenter.addObserver call in
        // MountManager.swift); the extension must post exactly that
        // name or the refresh never reaches the app.
        #expect(FinderSyncExtension.refreshNotification == "org.openmount.app.refreshFolder")
    }

    @Test func postedNotificationCarriesTheFolderPath() async {
        let box = NotificationBox()
        let token = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(rawValue: FinderSyncExtension.refreshNotification),
            object: nil,
            queue: nil
        ) { note in
            box.record(note.userInfo?["path"] as? String)
        }
        defer { DistributedNotificationCenter.default().removeObserver(token) }

        FinderSyncExtension.postRefreshNotification(path: "/Volumes/Example Drive")

        // 30 s, not 5: distnoted delivery is asynchronous OS work, and
        // on a loaded CI runner the hop can outlive a short budget
        // (observed once in CI on 2026-12-13 with identical content
        // passing locally and on rerun). The same bounded-patience
        // shape every other real-process wait in this suite uses.
        let delivered = await waitFor(30) {
            box.paths.contains("/Volumes/Example Drive")
        }
        #expect(delivered)
    }

    @Test func refreshWithoutAHostTargetReturnsQuietly() {
        // No FinderSync host is attached in the harness, so
        // targetedURL() is nil: the action must return without
        // posting rather than crash or fire a pathless refresh.
        let finderSync = FinderSyncExtension()
        finderSync.refreshFolder(nil)
    }
}

/// Thread-safe receipt for the distributed-observer closure (the
/// delivery thread is not guaranteed to be the posting thread).
private final class NotificationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []

    func record(_ path: String?) {
        lock.lock()
        defer { lock.unlock() }
        if let path { received.append(path) }
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }
}

private func waitFor(
    _ timeout: TimeInterval,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return condition()
}
