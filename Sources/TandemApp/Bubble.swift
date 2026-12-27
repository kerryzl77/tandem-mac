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

// The composer's content view. It reports when the pointer enters or leaves.
private final class ComposerView: NSView {
    var hovered: (Bool) -> Void = { _ in }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],
                                       owner:self,userInfo:nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered(true) }
    override func mouseExited(with event: NSEvent) { hovered(false) }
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
    private var heading: NSTextField!, taskLabel: NSTextField!
    private var scroll: NSScrollView!
    private var microphone: NSButton!, speak: NSButton!
    private var closeButton: NSButton!
    // True after "×" hides the composer. Only a deliberate open or an approval shows it again.
    private(set) var minimized = false
    var editing: Bool { panel.isKeyWindow }
    private var phase = Phase.idle
    private var active = false, confirming = false
    private var showingPrompt = false
    var toggleMic: () -> Void = {}
    private var stop: NSButton!, yes: NSButton!, no: NSButton!, setup: NSButton!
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
    /// Called by "×" after the composer hides. The Controller ends the session here.
    var close: () -> Void = {}
    /// Called by the idle mic button to start a voice session.
    var startVoice: () -> Void = {}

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
        let v = ComposerView()
        panel.contentView = v
        v.hovered = { [weak self] inside in self?.hover(inside) }
        v.fill(.white,radius:18)
        heading = v.label("Idle",14,154,140,14,.semibold)
        microphone = v.button("Mute",self,#selector(micClicked),160,145,116)
        microphone.imagePosition = .imageLeading
        microphone.imageScaling = .scaleProportionallyDown
        // The square Stop. Its title stays "Stop" for code and the screen reader; only the symbol is drawn.
        stop = v.button("Stop",self,#selector(halt),278,145,38)
        stop.image = NSImage(systemSymbolName:"stop.fill",accessibilityDescription:"Stop")
        stop.imagePosition = .imageOnly
        stop.contentTintColor = Phase.error.color
        stop.toolTip = "Stop Tandem (⌘⇧.)"
        stop.setAccessibilityLabel("Stop Tandem")
        closeButton = v.button("×",self,#selector(closeClicked),320,145,38)
        closeButton.toolTip = "Close Tandem and end the session"
        closeButton.setAccessibilityLabel("Close and stop")
        closeButton.isHidden = true
        taskLabel = v.label("",14,124,336,13,.semibold)
        taskLabel.isHidden = true
        scroll = v.place(NSScrollView(),13,61,337,78)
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
        input.setAccessibilityLabel("Talk or type")
        input.target = self
        input.action = #selector(entered)
        input.cell?.sendsActionOnEndEditing = false
        speak = v.button("Speak",self,#selector(speakClicked),274,13,78)
        speak.image = NSImage(systemSymbolName:"mic.fill",accessibilityDescription:nil)
        speak.imagePosition = .imageLeading
        speak.imageScaling = .scaleProportionallyDown
        speak.toolTip = "Start a voice session"
        speak.setAccessibilityLabel("Speak to Tandem")
        setup = v.button("Setup",self,#selector(entered),274,13,78)
        setup.bezelColor = .tandem
        setup.setAccessibilityLabel("Open Setup")
        setup.isHidden = true
        no = v.button("No",self,#selector(decline),211,13,64)
        no.setAccessibilityLabel("Decline")
        yes = v.button("Yes",self,#selector(accept),277,13,73)
        yes.bezelColor = .tandem
        yes.setAccessibilityLabel("Approve")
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
        } else { panel.orderOut(nil); hover(false) }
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
        layoutBottomRow()
        show(focus:true)
    }

    @objc private func micClicked() { toggleMic() }
    @objc private func speakClicked() { startVoice() }
    // "×" hides the composer, then asks the Controller to end the session.
    @objc private func closeClicked() {
        minimized = true
        panel.acceptsText = false
        panel.orderOut(nil)
        hover(false)
        close()
    }
    func reveal() { minimized = false; show() }
    /// The pointer entered or left the composer. "×" shows only while it is inside.
    func hover(_ inside: Bool) {
        closeButton.isHidden = !inside
    }
    private func layoutBottomRow() {
        let unconfigured = requestSetup != nil
        setup.isHidden = !unconfigured || confirming
        speak.isHidden = unconfigured || active || confirming
        yes.isHidden = !confirming
        no.isHidden = !confirming
        let width: CGFloat = confirming ? 189 : setup.isHidden && speak.isHidden ? 334 : 254
        input.setFrameSize(NSSize(width:width,height:33))
    }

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
        microphone.setAccessibilityLabel(confirming ? "Microphone off during confirmation" :
            silent ? "Unmute microphone" : "Mute microphone")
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
    // `title` is the current task's title. It shows only while a session is active.
    func render(_ phase: Phase, _ message: String?, confirming: Bool = false, active: Bool = false,
                paused: Bool = false, microphoneMuted: Bool? = nil, title: String? = nil) {
        requestSetup = nil
        self.phase = phase
        self.active = active
        self.confirming = confirming
        let task = active ? (title ?? "").split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ") : ""
        taskLabel.stringValue = task
        taskLabel.toolTip = task.isEmpty ? nil : task
        taskLabel.setAccessibilityLabel(task.isEmpty ? nil : "Current task: " + task)
        taskLabel.isHidden = task.isEmpty
        scroll.frame.size.height = task.isEmpty ? 78 : 58
        // The field stays usable during work. A click into it takes control
        // first (Controller.handle), and a reveal during work never focuses it.
        input.isEnabled = true
        showingPrompt = phase == .listening && message == nil
        output.string = message ?? ""
        showMicrophone(muted:microphoneMuted,confirming:confirming)
        // An approval always shows. A composer closed with "×" otherwise stays closed.
        if confirming { minimized = false }
        if paused { heading.stringValue = "Waiting for you" }
        output.scrollToBeginningOfDocument(nil)
        layoutBottomRow()
        input.placeholderString = confirming ? "Type yes or no" : active && microphoneMuted != nil ? "Talk or type" : "Type a request"
        if confirming || !active { input.stringValue = "" }
        panel.stopShortcut = active ? { [weak self] in self?.cancel(PanelKeys.periodStop) } : nil
        stop.isHidden = !active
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
    // Whether a pointer event lands on the text field.
    func fieldInput(_ event: ObservedInput) -> Bool {
        guard panel.isVisible, let x = event.x, let y = event.y else { return false }
        let point = Displays.toAppKit(.init(x:x,y:y))
        return input.bounds.contains(input.convert(panel.convertPoint(fromScreen:point),from:nil))
    }
    // Put back words that could not be delivered, unless the user has typed since.
    func restoreDraft(_ text: String) {
        if input.stringValue.isEmpty { input.stringValue = text }
    }
    var draft: String { input.stringValue }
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
    // Submits the way Return in the field does.
    func enter(_ text: String) { input.stringValue = text; entered() }
    #endif
}
