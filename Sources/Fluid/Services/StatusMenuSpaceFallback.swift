//
//  StatusMenuSpaceFallback.swift
//  Fluid
//

import AppKit

/// Keeps the menu bar icon's menu visible over another app's full-screen
/// Space.
///
/// On macOS 27 the menu of a status item that belongs to an app with a Dock
/// icon (`.regular`) opens off the active Space while another app is full
/// screen: the icon highlights and nothing appears. Apps without a Dock icon
/// (`.accessory`, like Snapix) are not affected. MEASURED 2026-12-11 with
/// probe apps over a full-screen window: adding `.canJoinAllSpaces` and
/// `.fullScreenAuxiliary` to both menu windows, or opening the menu from a
/// panel already on that Space, still left it off screen; switching to
/// `.accessory` one run-loop turn before the menu orders in showed it within
/// 16 ms.
///
/// The fallback acts on what the menu window reports instead of guessing
/// whether a full-screen app is in front (`currentSystemPresentationOptions`
/// read 0 over full-screen Chrome). On the first tracking turn a hidden menu's
/// glass window is already off the active Space, and a menu on a desktop Space
/// is on it, at every sample from 0 to 100 ms. The hidden menu then closes,
/// the Dock icon goes (the Dock is hidden over a full-screen app anyway) and
/// the menu opens again. The Dock icon comes back a second after the menu
/// closes, or at once when the app comes forward (Settings…). That second
/// keeps Dock tile flips well apart: a tile added and removed again within a
/// few hundred ms can stay in the Dock for good.
@MainActor
final class StatusMenuSpaceFallback {
    static let restoreDelay: TimeInterval = 1.0

    private let reopen: () -> Void
    private let dockPolicy: () -> NSApplication.ActivationPolicy
    private let log: (String) -> Void
    private var menuOpen = false
    /// The hidden menu was cancelled; its close opens it again.
    private var reopenPending = false
    /// The menu being opened is that second attempt: never fall back twice
    /// for one click, even if a future macOS hides it without a Dock icon too.
    private var isReopening = false
    private var droppedDockIcon = false
    private var restoreWorkItem: DispatchWorkItem?
    private var activationObserver: NSObjectProtocol?

    init(
        reopen: @escaping () -> Void,
        dockPolicy: @escaping () -> NSApplication.ActivationPolicy,
        log: @escaping (String) -> Void
    ) {
        self.reopen = reopen
        self.dockPolicy = dockPolicy
        self.log = log
        self.activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreDockIcon(reason: "activation") }
        }
    }

    /// A menu window AppKit has ordered in that is not on the Space the user
    /// is looking at.
    static func hasMenuOffActiveSpace(_ windows: [NSWindow]) -> Bool {
        windows.contains { window in
            window.isVisible && window.level >= .popUpMenu && !window.isOnActiveSpace
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        self.menuOpen = true
        self.cancelRestore()
        let isReopening = self.isReopening
        self.isReopening = false
        guard !isReopening, NSApp.activationPolicy() == .regular else { return }
        // The menu's windows order in after this delegate call returns.
        RunLoop.main.perform(inModes: [.eventTracking, .default]) { [weak self, weak menu] in
            MainActor.assumeIsolated {
                guard let self, let menu, self.menuOpen else { return }
                self.reopenWithoutDockIconIfHidden(menu)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        self.menuOpen = false
        if self.reopenPending {
            self.reopenPending = false
            self.isReopening = true
            // At least one turn after the policy change, which is what the
            // menu needs to order in on the active Space.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reopen()
                    // A reopen that never opened must not leave the flag set
                    // for the next click. (`performClick` returns once the
                    // menu closes, so this normally finds it already cleared.)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        MainActor.assumeIsolated { self?.isReopening = false }
                    }
                }
            }
            return
        }
        self.scheduleRestore()
    }

    private func reopenWithoutDockIconIfHidden(_ menu: NSMenu) {
        guard NSApp.activationPolicy() == .regular, Self.hasMenuOffActiveSpace(NSApp.windows) else { return }
        self.log("Status menu opened off the active Space; reopening it without the Dock icon")
        NSApp.setActivationPolicy(.accessory)
        self.droppedDockIcon = true
        self.reopenPending = true
        menu.cancelTracking()
    }

    private func scheduleRestore() {
        guard self.droppedDockIcon else { return }
        self.cancelRestore()
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.restoreDockIcon(reason: "menu closed") }
        }
        self.restoreWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay, execute: workItem)
    }

    private func cancelRestore() {
        self.restoreWorkItem?.cancel()
        self.restoreWorkItem = nil
    }

    private func restoreDockIcon(reason: String) {
        guard self.droppedDockIcon, !self.menuOpen, !self.reopenPending else { return }
        self.cancelRestore()
        self.droppedDockIcon = false
        let policy = self.dockPolicy()
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
        self.log("Dock icon restored after the status menu (\(reason))")
    }
}
