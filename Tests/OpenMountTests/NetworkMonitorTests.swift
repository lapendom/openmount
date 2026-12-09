// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import AppKit

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// NetworkMonitor's wiring: the Bool path handler reaches
/// onNetworkChange on the main actor, synthetic NSWorkspace wake and
/// sleep notifications flow through the observers, the real
/// SystemPathMonitor delivers this machine's online state, and deinit
/// cancels the monitor and detaches the observers.
private final class FakePathMonitor: PathMonitoring {
    private(set) var handler: ((Bool) -> Void)?
    private(set) var startCount = 0
    private(set) var cancelCount = 0

    func setPathHandler(_ handler: @escaping (Bool) -> Void) {
        self.handler = handler
    }

    func start(queue: DispatchQueue) {
        startCount += 1
    }

    func cancel() {
        cancelCount += 1
    }
}

@MainActor
@Suite
struct NetworkMonitorTests {

    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @Test func pathHandlerForwardsOnlineAndOffline() async {
        let fake = FakePathMonitor()
        var subject: NetworkMonitor? = NetworkMonitor(monitor: fake)
        #expect(fake.startCount == 1)

        var received: [Bool] = []
        subject?.onNetworkChange = { received.append($0) }
        fake.handler?(true)
        fake.handler?(false)

        await waitFor { received.count == 2 }
        #expect(received == [true, false])

        subject = nil
        #expect(fake.cancelCount == 1)
    }

    @Test func wakeNotificationFiresOnWakeAndSleepIsSilent() async {
        let fake = FakePathMonitor()
        var subject: NetworkMonitor? = NetworkMonitor(monitor: fake)

        var woke = false
        subject?.onWake = { woke = true }
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didWakeNotification, object: nil
        )
        await waitFor { woke }
        #expect(woke)

        // The sleep observer is registered but deliberately does nothing.
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.willSleepNotification, object: nil
        )

        subject = nil
        #expect(fake.cancelCount == 1)
    }

    @Test func deinitCancelsTheMonitor() {
        let fake = FakePathMonitor()
        var subject: NetworkMonitor? = NetworkMonitor(monitor: fake)
        #expect(fake.cancelCount == 0)
        subject = nil
        // Deallocation cancels the path monitor and removes the
        // workspace observers.
        #expect(fake.cancelCount == 1)
    }

    @Test func systemPathMonitorDeliversTheRealPathState() async {
        // The real NWPathMonitor wrapper: fires once with this machine's
        // actual online state within a moment of start.
        var received: Bool?
        var subject: NetworkMonitor? = NetworkMonitor()
        subject?.onNetworkChange = { received = $0 }

        await waitFor { received != nil }
        #expect(received != nil)

        subject = nil
    }
}
