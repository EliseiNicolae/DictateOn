//
//  OverlaySpace.swift
//  Fluid
//

import AppKit

/// Keeps the dictation pill still on screen while the user switches desktops,
/// as Snapix's capture list does (this is Snapix's `OverlaySpace`).
///
/// A `.canJoinAllSpaces` panel is copied into every Space and slides out with
/// the old desktop during the switch animation, then appears on the new one.
/// Nothing public exempts a window from that slide. Windows added to a Space
/// of our own, created and shown through SkyLight SPI, are drawn outside the
/// per-desktop layers and stay put.
///
/// MEASURED 2026-12-11 on macOS 27.2 with a probe app: every symbol resolves
/// under its `CGS` name. A panel added before it is first ordered in belongs
/// to our Space only. One added after it has been on screen keeps its desktop
/// Spaces as well, so adopt at creation. An adopted panel still reports its
/// occlusion state as visible (the waiting shimmer depends on it), but
/// `isOnActiveSpace` reads false for it.
///
/// Every symbol is looked up at run time; with one missing nothing is adopted
/// and the panels slide with the desktop as before.
@MainActor
enum OverlaySpace {
    private typealias ConnectionFn = @convention(c) () -> UInt32
    private typealias CreateFn = @convention(c) (UInt32, Int32, CFDictionary?) -> UInt64
    private typealias LevelFn = @convention(c) (UInt32, UInt64, Int32) -> Void
    private typealias ShowFn = @convention(c) (UInt32, CFArray) -> Void
    private typealias WindowsFn = @convention(c) (UInt32, CFArray, CFArray) -> Void

    /// SkyLight exports these as `SLS…` and CoreGraphics re-exports them as
    /// `CGS…`; a future macOS may drop either name.
    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        for prefix in ["CGS", "SLS"] {
            if let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), prefix + name) {
                return unsafeBitCast(pointer, to: T.self)
            }
        }
        return nil
    }

    private static let connection: UInt32? = {
        // 0 means "no WindowServer connection", not a usable id.
        guard let cid = symbol("MainConnectionID", as: ConnectionFn.self)?(), cid != 0 else { return nil }
        return cid
    }()

    private static let addWindows = symbol("AddWindowsToSpaces", as: WindowsFn.self)
    private static let removeWindows = symbol("RemoveWindowsFromSpaces", as: WindowsFn.self)

    private static let space: UInt64? = {
        guard let cid = connection, addWindows != nil,
              let create = symbol("SpaceCreate", as: CreateFn.self),
              let show = symbol("ShowSpaces", as: ShowFn.self)
        else {
            DebugLogger.shared.warning("Space SPI unavailable; the overlay slides with desktop switches", source: "OverlaySpace")
            return nil
        }
        let sid = create(cid, 1, nil)
        guard sid != 0 else {
            DebugLogger.shared.warning("SpaceCreate returned 0; the overlay slides with desktop switches", source: "OverlaySpace")
            return nil
        }
        symbol("SpaceSetAbsoluteLevel", as: LevelFn.self)?(cid, sid, 0)
        show(cid, [sid] as CFArray)
        return sid
    }()

    /// Keep `window` still through desktop switches. Call it once, right after
    /// creating the window and before it is first ordered in; membership
    /// survives `orderOut`, `orderFront` and frame changes. A window built
    /// with `defer: true` has no number yet and is skipped.
    static func adopt(_ window: NSWindow) {
        guard let cid = connection, let sid = space, let addWindows, window.windowNumber > 0 else { return }
        addWindows(cid, [window.windowNumber] as CFArray, [sid] as CFArray)
    }

    /// Hand membership back before a window goes away for good. The
    /// WindowServer recycles window numbers, so a stale entry would adopt
    /// whichever window gets that number next.
    static func release(_ window: NSWindow) {
        guard let cid = connection, let sid = space, let removeWindows, window.windowNumber > 0 else { return }
        removeWindows(cid, [window.windowNumber] as CFArray, [sid] as CFArray)
    }

    /// The way an adopted window goes away for good: membership back, then
    /// ordered out.
    static func retire(_ window: NSWindow) {
        self.release(window)
        window.orderOut(nil)
    }
}
