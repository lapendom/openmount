// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI
import Combine
import AppKit

/// Owns the NSStatusItem, the NSPopover hosting the SwiftUI menu bar view,
/// and the right-click menu. The icon reflects overall mount health.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let mounts: MountManager
    private var cancellable: AnyCancellable?

    /// The status bar button, exposed read-only so the probe harness can
    /// assert the icon and simulate clicks outside a real app run loop.
    var statusButton: NSButton? {
        statusItem.button
    }


    init(mounts: MountManager, popoverContent: NSViewController) {
        self.mounts = mounts
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: Brand.appName)
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = popoverContent

        cancellable = mounts.$runtimes
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
        updateIcon()
    }

    // MARK: Icon

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let symbolName: String
        if mounts.runtimes.values.contains(where: { runtime in
            if case .failed = runtime.phase { return true }
            return false
        }) {
            symbolName = "externaldrive.badge.exclamationmark"
        } else if mounts.runtimes.values.contains(where: { $0.phase == .mounted }) {
            symbolName = "externaldrive.fill"
        } else {
            symbolName = "externaldrive"
        }
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: Brand.appName)
    }

    // MARK: Interactions

    @objc private func statusItemClicked() {
        let isRightClick = NSApp.currentEvent?.type == .rightMouseUp
        handleStatusClick(isRightClick: isRightClick)
    }

    /// Branch body, split from the @objc wrapper so tests drive it
    /// deterministically (posting synthesized events into the shared
    /// event queue starved parallel suites of main-actor time on CI).
    func handleStatusClick(isRightClick: Bool) {
        if isRightClick {
            showMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            // Accessory apps are inactive by default; on a secondary
            // display's Space an inactive app's popover is not in the
            // key-window chain - buttons render but clicks never fire
            // (the "add button does nothing on the second monitor" bug).
            // The window guard: activate() blocks forever on a headless
            // runner (no window-server session); a button in a real
            // menu bar always has a window.
            if button.window != nil {
                NSApp.activate(ignoringOtherApps: true)
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "About \(Brand.appName)", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit \(Brand.appName)", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items {
            item.target = self
        }
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        // Reset so left-click goes back to toggling the popover.
        statusItem.menu = nil
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
