//
//  OverlayScreenResolver.swift
//  Fluid
//

import AppKit

enum OverlayScreenResolver {
    static func screenForCurrentPointer() -> NSScreen? {
        self.screenContainingPointer() ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// The display under the pointer, or nil when no display holds it. No
    /// fallback on purpose: following the pointer onto `NSScreen.main` (the
    /// key window's display) would move the overlay away from the pointer.
    /// `NSMouseInRect` counts the top edge, where `NSEvent.mouseLocation`
    /// can sit and `CGRect.contains` says no.
    static func screenContainingPointer() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) }
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Inside a display's edges, the band where a pointer is more likely a
    /// flick past the edge from the neighbouring display than a move onto
    /// this one. The overlay waits longer before following it there.
    static let followEdgeBand: CGFloat = 160

    /// Whether `pointer` sits within `followEdgeBand` of an edge of
    /// `screenFrame`: of any edge, or, `facing` another display's frame, only
    /// of the edges that face it. A flick past the shared edge turns back
    /// through it, while the far edges are where a real move ends. A display
    /// too small for the band all round counts as edge everywhere.
    static func pointerNearEdge(_ pointer: CGPoint, of screenFrame: CGRect, facing other: CGRect? = nil) -> Bool {
        let deep = screenFrame.insetBy(dx: self.followEdgeBand, dy: self.followEdgeBand)
        guard !deep.isNull, !deep.isEmpty else { return true }
        guard let other else { return !deep.contains(pointer) }
        var near = false
        if other.maxX <= screenFrame.minX { near = near || pointer.x < deep.minX }
        if other.minX >= screenFrame.maxX { near = near || pointer.x > deep.maxX }
        if other.maxY <= screenFrame.minY { near = near || pointer.y < deep.minY }
        if other.minY >= screenFrame.maxY { near = near || pointer.y > deep.maxY }
        return near
    }
}
