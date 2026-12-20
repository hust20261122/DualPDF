import AppKit

/// Double clicks on the title bar, which zoom a window or do what the reader chose
/// in System Settings. A SwiftUI window with a `toolbarBackground` of its own, as
/// the reading themes need, ignores them (seen on macOS 27.2).
@MainActor
enum TitleBarClicks {
    private static var monitor: Any?
    /// the window whose second click went down on the title bar
    private static weak var pressed: NSWindow?

    static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            MainActor.assumeIsolated { handle(event) } ? nil : event
        }
    }

    /// Returns true when the event is used up. AppKit never sees the second click,
    /// so nothing happens twice where it would work by itself.
    private static func handle(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseUp {
            guard let window = pressed else { return false }
            pressed = nil
            if event.window === window { perform(on: window) }
            return true
        }
        pressed = nil
        guard event.clickCount == 2, let window = event.window, isFree(event.locationInWindow, in: window) else { return false }
        pressed = window
        return true
    }

    /// Whether this point is on the title bar, but not on a button or another control.
    static func isFree(_ point: NSPoint, in window: NSWindow) -> Bool {
        guard window.styleMask.contains(.titled), window.styleMask.contains(.resizable), !window.styleMask.contains(.fullScreen),
              !(window is NSPanel), window.attachedSheet == nil,
              let frameView = window.contentView?.superview,
              point.y > window.contentLayoutRect.maxY, point.y < window.frame.height - 3,       // the edge resizes
              let hit = frameView.hitTest(frameView.convert(point, from: nil)) else { return false }
        var view: NSView? = hit
        while let v = view, v !== window.contentView, v !== frameView {
            if v is NSControl, (v as? NSTextField)?.isEditable != false { return false }
            // what SwiftUI draws into a toolbar item; the space around it belongs to the bar
            if v.superview.map({ String(describing: type(of: $0)).hasPrefix("NSToolbarItemViewer") }) == true { return false }
            view = v.superview
        }
        return true
    }

    private static func perform(on window: NSWindow) {
        let system = UserDefaults.standard       // includes the system's own settings
        switch system.string(forKey: "AppleActionOnDoubleClick") {
        case "None": break
        case "Minimize": window.performMiniaturize(nil)
        case nil where system.bool(forKey: "AppleMiniaturizeOnDoubleClick"): window.performMiniaturize(nil)
        default: if window.isZoomable { window.performZoom(nil) }
        }
    }
}
