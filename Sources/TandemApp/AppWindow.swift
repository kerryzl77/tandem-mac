import AppKit

/// Every window Tandem draws. Only the running app may put one on screen or take the keyboard:
/// main.swift turns `onScreen` on, and a test process never runs main.swift. There a window keeps
/// its state, so the code around it behaves the same, but the window server is never asked to show it.
class AppWindow: NSPanel {
    static var onScreen = false
    private var ordered = false, keyed = false

    override var isVisible: Bool { Self.onScreen ? super.isVisible : ordered }
    /// True while the keyboard types into this window.
    var hasKeys: Bool { Self.onScreen ? isKeyWindow : keyed }
    override func orderFrontRegardless() { if Self.onScreen { super.orderFrontRegardless() } else { ordered = true } }
    override func orderFront(_ sender: Any?) { if Self.onScreen { super.orderFront(sender) } else { ordered = true } }
    override func orderBack(_ sender: Any?) { if Self.onScreen { super.orderBack(sender) } else { ordered = true } }
    override func makeKeyAndOrderFront(_ sender: Any?) {
        if Self.onScreen { super.makeKeyAndOrderFront(sender) } else { ordered = true }
    }
    override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
        if Self.onScreen || place == .out { super.order(place,relativeTo:other) }
        if !Self.onScreen { ordered = place != .out }
    }
    override func setIsVisible(_ flag: Bool) { flag ? orderFront(nil) : orderOut(nil) }
    override func orderOut(_ sender: Any?) { ordered = false; keyed = false; super.orderOut(sender) }
    override func makeKey() { if Self.onScreen { super.makeKey() } else { keyed = canBecomeKey } }
    /// Brings the whole app forward.
    static func activateApp() { if onScreen { NSApp.activate() } }
}
