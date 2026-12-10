// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import AppKit

/// Standalone Swift Testing entry point (replaces `swift test` when SwiftPM
/// is unavailable). Uses the same entry point `swift test` drives; runs
/// every @Test in this module and exits non-zero on any failure.
@main
struct TestRunner {
    static func main() async {
        // Process-wide terminate guard: no test may ever terminate the
        // process via NSApp.terminate. Headless menu-bar click tests can,
        // under event-timing, dispatch the status-item right-click branch
        // into real NSMenu tracking, whose Quit item fires terminate; with
        // no delegate installed that exits the process mid-run (exit 0)
        // while parallel suites are still in flight - observed as the
        // silent partial-coverage failures. This delegate makes
        // termination always cancel, for the whole run.
        final class TerminateGuard: NSObject, NSApplicationDelegate {
            func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
                .terminateCancel
            }
        }
        let terminateGuard = TerminateGuard()
        NSApplication.shared.delegate = terminateGuard

        let exitCode: CInt = await Testing.__swiftPMEntryPoint()
        withExtendedLifetime(terminateGuard) {}
        exit(exitCode)
    }
}
