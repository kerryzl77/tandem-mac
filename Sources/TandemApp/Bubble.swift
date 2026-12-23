import AppKit
import TandemInput

final class Panel: NSPanel {
    var stopShortcut: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // A directly addressed AppKit event may never traverse the session tap.
        // Shift changes the character to ">" on US keyboards. Use the key code.
        if let stopShortcut, event.type == .keyDown, !event.isARepeat,
           event.keyCode == Keys.codes["."], event.modifierFlags.contains([.command,.shift]) {
            stopShortcut()
            return true
        }
        guard event.type == .keyDown, event.modifierFlags.intersection([.command,.option,.control,.shift]) == .command,
              let editor = firstResponder as? NSTextView, editor.isEditable else {
            return super.performKeyEquivalent(with:event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "v": editor.paste(nil)
        case "c": editor.copy(nil)
        case "x": editor.cut(nil)
        case "z": editor.undoManager?.undo()
        default: return super.performKeyEquivalent(with:event)
        }
        return true
    }
    var acceptsText = false
    override var canBecomeKey: Bool { acceptsText }
    override var canBecomeMain: Bool { false }
    init(width: CGFloat, height: CGFloat) {
        super.init(contentRect:NSRect(x:0,y:0,width:width,height:height),
                   styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        appearance = NSAppearance(named:.aqua)
        hasShadow = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }
}

private final class RequestField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isEnabled }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        (window as? Panel)?.acceptsText = true
        window?.makeKey()
        super.mouseDown(with:event)
    }
}

private final class Orb: NSView {
    var clicked: () -> Void = {}
    var moved: () -> Void = {}
    private var start = CGPoint.zero, base = CGPoint.zero
    private var dragged = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) {
        if let menu { NSMenu.popUpContextMenu(menu,with:event,for:self) }
    }
    override func mouseDown(with event: NSEvent) {
        start = NSEvent.mouseLocation
        base = window!.frame.origin
        dragged = false
    }
    override func mouseDragged(with event: NSEvent) {
        let point = NSEvent.mouseLocation
        let dx = point.x-start.x, dy = point.y-start.y
        guard dragged || hypot(dx,dy) > 3 else { return }
        dragged = true
        let area = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) })?.visibleFrame ?? window!.screen!.visibleFrame
        window?.setFrameOrigin(NSPoint(x:max(area.minX,min(area.maxX-44,base.x+dx)),
                                       y:max(area.minY,min(area.maxY-44,base.y+dy))))
        moved()
    }
    override func mouseUp(with event: NSEvent) { if !dragged { clicked() } }
    func render(_ state: Phase, title: String, muted: Bool, typed: Bool) {
        subviews.forEach { $0.removeFromSuperview() }
        fill(state.color,radius:22)
        layer?.cornerCurve = .circular
        symbol(muted ? "mic.slash.fill" : typed ? "keyboard" : state.icon,x:9,y:9,size:26,color:.white)
        toolTip = "Tandem • " + title
        setAccessibilityLabel(toolTip)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }
}

@MainActor final class Bubble: NSObject {
    private let ball = Panel(width:44,height:44), panel = Panel(width:364,height:190)
    private let orb = Orb()
    private let preferences: UserDefaults
    private static let location = "bubbleOrigin"

    static func taskTitle(_ text: String?) -> String {
        let words = (text ?? "").split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
        let font = NSFont.systemFont(ofSize:14)
        var title = String(words.prefix(120))
        if title.isEmpty { return "Working on your Mac…" }
        let limit: CGFloat = 307
        while !title.isEmpty && (title as NSString).size(withAttributes:[.font:font]).width > limit {
            title.removeLast()
        }
        return title == words ? title : title + "…"
    }

    private func rememberPosition() {
        preferences.set(NSStringFromPoint(ball.frame.origin),forKey:Self.location)
    }
    private let input = RequestField()
    private let output = NSTextView()
    private var heading: NSTextField!
    private var microphone: NSButton!
    private var minimize: NSButton!
    private(set) var minimized = false
    var editing: Bool { panel.isKeyWindow }
    private var phase = Phase.idle
    private var showingPrompt = false
    var toggleMic: () -> Void = {}
    private var stop: NSButton!, yes: NSButton!, no: NSButton!, submit: NSButton!
    var controlMenu: NSMenu? {
        get { orb.menu }
        set { orb.menu = newValue }
    }
    private var requestSetup: (() -> Void)?
    var start: () -> Void = {}
    var cancel: (String) -> Void = { _ in }
    var answer: (Bool) -> Void = { _ in }
    var send: (String) -> Void = { _ in }
    var accepts: () -> Bool = { true }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        super.init()
        ball.contentView = orb
        orb.clicked = { [weak self] in self?.start() }
        orb.moved = { [weak self] in self?.position(); self?.rememberPosition() }
        let area = NSScreen.screens[0].visibleFrame
        ball.setFrameOrigin(NSPoint(x:area.maxX-70,y:area.minY+72))
        if let saved = preferences.string(forKey:Self.location) {
            let point = NSPointFromString(saved)
            if NSScreen.screens.contains(where:{ $0.visibleFrame.contains(NSRect(origin:point,size:ball.frame.size)) }) {
                ball.setFrameOrigin(point)
            }
        }
        let v = panel.contentView!
        v.fill(.white,radius:18)
        heading = v.label("Idle",14,154,112,14,.semibold)
        microphone = v.button("Mute",self,#selector(micClicked),128,145,116)
        microphone.imagePosition = .imageLeading
        microphone.imageScaling = .scaleProportionallyDown
        minimize = v.button("×",self,#selector(hidePanel),320,145,38)
        minimize.toolTip = "Minimize Tandem"
        minimize.setAccessibilityLabel(minimize.toolTip)
        stop = v.button("Stop",self,#selector(halt),246,145,72)
        stop.contentTintColor = Phase.error.color
        let scroll = v.place(NSScrollView(),13,61,337,78)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        output.isEditable = false
        output.isRichText = false
        output.font = .systemFont(ofSize:14)
        output.textColor = .ink
        output.isVerticallyResizable = true
        output.autoresizingMask = [.width]
        output.textContainer?.widthTracksTextView = true
        output.frame = scroll.contentView.bounds
        scroll.documentView = output
        v.place(input,16,16,271,33)
        input.controlSize = .large
        input.setAccessibilityLabel("Request")
        input.target = self
        input.action = #selector(entered)
        input.cell?.sendsActionOnEndEditing = false
        submit = v.button("Go",self,#selector(entered),290,13,60)
        submit.bezelColor = .tandem
        no = v.button("No",self,#selector(decline),211,13,64)
        yes = v.button("Yes",self,#selector(accept),277,13,73)
        yes.bezelColor = .tandem
        render(.idle,"Ready when you are.")
    }
    func position() {
        let r = ball.frame, area = ball.screen?.visibleFrame ?? NSScreen.screens[0].visibleFrame
        let x = r.minX-374 >= area.minX ? r.minX-374 : r.maxX+10
        panel.setFrameOrigin(CGPoint(x:x,y:min(area.maxY-190,max(area.minY,r.minY-10))))
    }
    func show(expanded: Bool = true, focus: Bool = false) {
        if focus { minimized = false }
        ball.orderFrontRegardless()
        if expanded && !minimized {
            position()
            panel.orderFrontRegardless()
            if focus { panel.acceptsText = true; panel.makeKey(); panel.makeFirstResponder(input) }
        } else { panel.orderOut(nil) }
    }
    func releaseFocus() {
        let wasKey = panel.isKeyWindow
        if wasKey { panel.orderOut(nil) }
        panel.acceptsText = false
        if wasKey { panel.orderFrontRegardless() }
    }
    func showUnconfigured(setup: @escaping () -> Void) {
        render(.idle,"An API key is needed. Choose Setup to open Welcome.")
        requestSetup = setup
        submit.title = "Setup"
        submit.setFrameOrigin(NSPoint(x:274,y:13))
        submit.setFrameSize(NSSize(width:78,height:38))
        input.setFrameSize(NSSize(width:254,height:33))
        show(focus:true)
    }

    @objc private func micClicked() { toggleMic() }
    @objc private func hidePanel() {
        minimized = true
        panel.acceptsText = false
        panel.orderOut(nil)
    }
    func reveal() { minimized = false; show() }

    func showQuitNotice() {
        let notice = "Updates can proceed after the session ends. Run the installer again then."
        orb.toolTip = notice
        orb.setAccessibilityLabel(notice)
        // Preserve the phase icon, focus and any pending confirmation.
        guard panel.isVisible, !output.string.hasPrefix(notice) else { return }
        output.string = notice + "\n" + output.string
        output.scrollToBeginningOfDocument(nil)
    }

    func showMicrophone(muted: Bool?, confirming: Bool) {
        let silent = muted == true || confirming
        microphone.isHidden = muted == nil
        microphone.isEnabled = !confirming && muted != nil
        microphone.title = confirming ? "Muted" : silent ? "Unmute" : "Mute"
        microphone.image = NSImage(systemSymbolName:silent ? "mic.slash.fill" : "mic.fill",accessibilityDescription:nil)
        microphone.toolTip = confirming ? "Microphone off during confirmation" :
            silent ? "Unmute microphone" : "Mute microphone and keep listening to replies"
        microphone.setAccessibilityLabel(microphone.toolTip)
        let showMuted = phase == .listening && muted == true
        let typed = phase == .listening && muted == nil
        let title = showMuted ? "Mic muted" : typed ? "Text only" : phase.rawValue
        orb.render(phase,title:title,muted:showMuted,typed:typed)
        heading.stringValue = title
        if showingPrompt {
            if typed { output.string = "Voice is off. Type a request." }
            else if showMuted { output.string = "Screen sharing continues. Type a request or click Unmute to speak." }
            else { output.string = "Speak or type a request." }
        }
        heading.textColor = phase.color
    }

    // A nil message shows the live prompt. Toggling mute must preserve an answer.
    func render(_ phase: Phase, _ message: String?, confirming: Bool = false, active: Bool = false,
                paused: Bool = false, microphoneMuted: Bool? = nil) {
        requestSetup = nil
        submit.title = "Go"
        submit.setFrameOrigin(NSPoint(x:290,y:13))
        submit.setFrameSize(NSSize(width:60,height:38))
        self.phase = phase
        // A reveal cannot redirect an in-flight batch into our own editor.
        input.isEnabled = phase != .acting
        showingPrompt = phase == .listening && message == nil
        output.string = message ?? ""
        showMicrophone(muted:microphoneMuted,confirming:confirming)
        minimize.isHidden = !active
        if confirming || !active { minimized = false }
        if paused { heading.stringValue = "Waiting for you" }
        output.scrollToBeginningOfDocument(nil)
        yes.isHidden = !confirming
        no.isHidden = !confirming
        submit.isHidden = confirming
        input.setFrameSize(NSSize(width:confirming ? 189 : 271,height:33))
        input.placeholderString = confirming ? "Type yes or no" : "Ask Tandem…"
        if confirming || !active { input.stringValue = "" }
        panel.stopShortcut = active ? { [weak self] in self?.cancel(PanelKeys.periodStop) } : nil
        stop.title = active ? "Stop" : "Close"
        stop.contentTintColor = active ? Phase.error.color : .secondaryInk
    }
    static func clearOrigin(for point: CGPoint, in area: CGRect) -> CGPoint {
        CGPoint(x:point.x > area.midX ? area.minX+20 : area.maxX-64,
                y:point.y > area.midY ? area.minY+40 : area.maxY-200)
    }
    func clear(_ point: CGPoint) -> Bool {
        let target = Displays.toAppKit(point)
        guard let screen = ball.screen,
              ball.frame.contains(target) || (panel.isVisible && panel.frame.contains(target)) else { return false }
        ball.setFrameOrigin(Self.clearOrigin(for:target,in:screen.visibleFrame))
        position()
        return true
    }
    func controlInput(_ event: ObservedInput) -> Bool {
        if let x = event.x, let y = event.y {
            let point = Displays.toAppKit(.init(x:x,y:y))
            return (panel.isVisible && panel.frame.contains(point)) || ball.frame.contains(point)
        }
        return panel.isKeyWindow
    }
    @objc private func halt() { cancel("Stopped") }
    @objc private func accept() { releaseFocus(); answer(true) }
    @objc private func decline() { releaseFocus(); answer(false) }
    @objc private func entered() {
        if let requestSetup {
            releaseFocus()
            requestSetup()
            return
        }
        let text = input.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        // Keep a draft that cannot be sent yet.
        guard !text.isEmpty, accepts() else { return }
        input.stringValue = ""
        releaseFocus()
        send(text)
    }
    #if DEBUG
    var views: [NSView] { [orb,panel.contentView!] }
    func placeOrb(at point: CGPoint, remember: Bool = false) { ball.setFrameOrigin(point); position(); if remember { rememberPosition() } }
    func choose(_ approve: Bool) { (approve ? yes : no)?.performClick(nil) }
    func enter(_ text: String) { input.stringValue = text; submit.performClick(nil) }
    #endif
}
