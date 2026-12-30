import AppKit
import TandemInput

final class Panel: NSPanel {
    var stopShortcut: (() -> Void)?
    private var tabMonitor: Any?
    private var reviewStarted = TimeInterval.infinity
    var reviewShortcut: (() -> Void)? {
        didSet {
            if let tabMonitor { NSEvent.removeMonitor(tabMonitor) }
            tabMonitor = nil
            guard reviewShortcut != nil else { return }
            reviewStarted = ProcessInfo.processInfo.systemUptime
            // The countdown deliberately leaves the editor in the other app
            // focused. A key sent directly to Tandem can have no key window.
            tabMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
                self?.handleReviewTab(event) == true ? nil : event
            }
        }
    }
    isolated deinit {
        if let tabMonitor { NSEvent.removeMonitor(tabMonitor) }
    }
    private func handleReviewTab(_ event:NSEvent) -> Bool {
        guard let reviewShortcut, event.type == .keyDown, !event.isARepeat, event.timestamp >= reviewStarted,
              event.keyCode == Keys.codes["tab"],
              event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty else { return false }
        reviewShortcut()
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleReviewTab(event) { return true }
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

// A passive overlay. Only Decision can authorize a send, never the animation.
@MainActor final class SendCountdown: NSView {
    private let ring = CAShapeLayer()
    private var duration = Decision.seconds
    private let title = NSTextField(labelWithString:"")
    private let hint = NSTextField(labelWithString:"Tab to send  ·  Esc to cancel")
    private let cancel = NSButton()
    var onCancel: () -> Void = {}

    init() {
        super.init(frame:NSRect(x:0,y:0,width:248,height:64))
        fill(NSColor(rgb:0x46474C).withAlphaComponent(0.97),radius:20)
        let path = CGMutablePath()
        path.addArc(center:CGPoint(x:24,y:32),radius:10,startAngle:.pi/2,endAngle:2.5 * .pi,clockwise:false)
        for shape in [CAShapeLayer(),ring] {
            shape.path = path
            shape.lineWidth = 3
            shape.lineCap = .round
            shape.fillColor = nil
            shape.strokeColor = NSColor.white.withAlphaComponent(shape === ring ? 1 : 0.25).cgColor
            layer?.addSublayer(shape)
        }
        for field in [title,hint] {
            addSubview(field)
            field.lineBreakMode = .byTruncatingTail
            field.textColor = .white
        }
        title.font = .systemFont(ofSize:13,weight:.semibold)
        title.frame = NSRect(x:43,y:33,width:169,height:18)
        hint.font = .systemFont(ofSize:11,weight:.medium)
        hint.frame = NSRect(x:43,y:14,width:175,height:16)
        cancel.frame = NSRect(x:213,y:17,width:30,height:30)
        cancel.isBordered = false
        cancel.image = NSImage(systemSymbolName:"xmark",accessibilityDescription:"Cancel send")
        cancel.imagePosition = .imageOnly
        cancel.contentTintColor = .white
        cancel.setAccessibilityLabel("Cancel send")
        cancel.target = self
        cancel.action = #selector(cancelSend)
        cancel.sendAction(on:.leftMouseDown)
        addSubview(cancel)
    }
    required init?(coder:NSCoder) { nil }
    @objc private func cancelSend() { onCancel() }

    func start(_ label: String, seconds: Int = Decision.seconds) {
        let destination = label.split(separator:"\n").first.map(String.init) ?? "Send"
        title.stringValue = destination
        title.setAccessibilityLabel(label)
        title.toolTip = label
        let sweep = CABasicAnimation(keyPath:"strokeEnd")
        sweep.fromValue = 1
        sweep.toValue = 0
        sweep.duration = Double(seconds)
        sweep.timingFunction = CAMediaTimingFunction(name:.linear)
        duration = seconds
        ring.add(sweep,forKey:"countdown")
        tick(seconds)
    }
    func tick(_ seconds: Int) {
        // Keep the nonanimated layer accurate for snapshots and reduced motion.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.strokeEnd = CGFloat(seconds) / CGFloat(duration)
        CATransaction.commit()
        hint.stringValue = "\(seconds)s  ·  Tab to send  ·  Esc cancels"
    }
    func reset() {
        ring.removeAllAnimations()
        title.stringValue = ""
        title.toolTip = nil
        title.setAccessibilityLabel(nil)
    }
}

@MainActor final class Bubble: NSObject {
    private let ball = Panel(width:44,height:44), panel = Panel(width:260,height:42)
    private let note = Panel(width:368,height:80)
    private let noteView = NSTextView()
    private let noteScroll = NSScrollView()
    private let bar = NSView()
    private let reviewPanel = Panel(width:248,height:64)
    private let sendCountdown = SendCountdown()
    private let detail = NSView()
    private let badge = NSView()
    private let grey = NSColor(rgb:0x595A60).withAlphaComponent(0.95)
    private var anchor: NSPoint?
    private var shortStatus = ""
    private var retainedAnswer: String?
    private var hasDetail = false
    private var noteOpen = false
    private var barY: CGFloat = 0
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
    var reviewShortcut: (() -> Void)? {
        get { panel.reviewShortcut }
        set { panel.reviewShortcut = newValue }
    }
    private var phase = Phase.idle
    private var active = false, confirming = false
    private var showingPrompt = false
    var toggleMic: () -> Void = {}
    private var stop: NSButton!, yes: NSButton!, no: NSButton!, setup: NSButton!
    var controlMenu: NSMenu? {
        get { orb.menu }
        set { orb.menu = newValue; bar.menu = newValue }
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
        reviewPanel.contentView = sendCountdown
        sendCountdown.onCancel = { [weak self] in self?.decline() }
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
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        for view in [bar,detail,badge] {
            v.addSubview(view)
            view.fill(grey,radius:14)
        }
        bar.layer?.cornerRadius = 19
        let page = NSView()
        note.contentView = page
        page.fill(NSColor(rgb:0x34353B),radius:16)
        note.isMovableByWindowBackground = true
        page.addSubview(noteScroll)
        noteScroll.hasVerticalScroller = true
        noteScroll.autohidesScrollers = true
        noteScroll.drawsBackground = false
        noteView.drawsBackground = false
        noteView.textColor = .white
        noteView.font = .systemFont(ofSize:15,weight:.medium)
        noteView.isEditable = false
        noteView.isRichText = false
        noteView.isVerticallyResizable = true
        noteView.autoresizingMask = [.width]
        noteView.textContainer?.widthTracksTextView = true
        noteScroll.documentView = noteView
        let dismiss = page.button("×",self,#selector(hideNote),332,8,28)
        dismiss.isBordered = false
        dismiss.image = NSImage(systemSymbolName:"xmark",accessibilityDescription:"Dismiss")
        dismiss.imagePosition = .imageOnly
        dismiss.contentTintColor = .white
        dismiss.setAccessibilityLabel("Dismiss on-screen text")
        dismiss.autoresizingMask = [.minYMargin]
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
        // A press before zero must veto the send even when the mouse is released later.
        no.sendAction(on:.leftMouseDown)
        no.setAccessibilityLabel("Decline")
        yes = v.button("Yes",self,#selector(accept),277,13,73)
        for button in [yes!,no!] {
            button.isBordered = false
            button.fill(button === yes ? .white : NSColor(rgb:0x35363B),radius:13)
            button.attributedTitle = NSAttributedString(string:button.title,
                attributes:[.font:NSFont.systemFont(ofSize:13,weight:.semibold),
                            .foregroundColor:button === yes ? NSColor.ink : NSColor.white])
        }
        yes.setAccessibilityLabel("Approve")
        heading.isHidden = true
        scroll.drawsBackground = false
        output.drawsBackground = false
        output.textColor = .white
        input.isBordered = false
        input.drawsBackground = false
        input.textColor = .white
        input.font = .systemFont(ofSize:13,weight:.semibold)
        input.focusRingType = .none
        taskLabel.textColor = .white
        taskLabel.font = .systemFont(ofSize:12,weight:.medium)
        taskLabel.alignment = .center
        for button in [microphone!,stop!,speak!,closeButton!] {
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.controlSize = .small
            button.contentTintColor = .white
            button.imagePosition = .imageOnly
        }
        closeButton.image = NSImage(systemSymbolName:"xmark.circle.fill",accessibilityDescription:"Close")
        stop.image = NSImage(systemSymbolName:"stop.circle.fill",accessibilityDescription:"Stop")
        stop.symbolConfiguration = .init(pointSize:22,weight:.medium)
        render(.idle,nil)
    }
    func position() {
        let area = ball.screen?.visibleFrame ?? NSScreen.screens[0].visibleFrame
        let top = anchor ?? CGPoint(x:area.midX,y:area.maxY-10)
        let size = panel.frame.size
        panel.setFrameOrigin(CGPoint(x:max(area.minX,min(area.maxX-size.width,top.x-size.width/2)),
                                     y:max(area.minY,min(area.maxY,top.y)-size.height)))
    }
    func show(expanded: Bool = true, focus: Bool = false) {
        if focus { minimized = false }
        if expanded && !minimized {
            ball.orderOut(nil)
            position()
            panel.orderFrontRegardless()
            if !focus && !panel.acceptsText { panel.makeFirstResponder(nil) }
            if focus { panel.acceptsText = true; panel.makeKey(); panel.makeFirstResponder(input) }
        } else { panel.orderOut(nil); ball.orderFrontRegardless(); hover(false) }
    }

    @objc func hideNote() {
        noteOpen = false
        note.orderOut(nil)
        noteView.string = ""
    }
    @discardableResult func showNote(_ text: String) -> Bool {
        let area = panel.screen?.visibleFrame ?? NSScreen.screens[0].visibleFrame
        let height = Self.textHeight(text,width:310,font:noteView.font!,maxHeight:min(330,area.height*0.5))
        note.setContentSize(NSSize(width:368,height:height+28))
        noteScroll.frame = NSRect(x:10,y:14,width:320,height:height)
        noteView.frame = noteScroll.contentView.bounds
        noteView.string = text
        noteView.scrollToBeginningOfDocument(nil)
        if !noteOpen {
            note.setFrameOrigin(CGPoint(x:area.maxX-384,y:area.minY+32))
        }
        note.orderFrontRegardless()
        noteOpen = note.isVisible
        return noteOpen
    }
    static func textHeight(_ text: String, width: CGFloat, font: NSFont, maxHeight: CGFloat) -> CGFloat {
        let rect = (text as NSString).boundingRect(with:NSSize(width:width,height:10000),
                options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font])
        return min(maxHeight,max(22,ceil(rect.height)+4))
    }
    func releaseFocus() {
        let wasKey = panel.isKeyWindow
        panel.makeFirstResponder(nil)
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
        hideNote()
        ball.orderFrontRegardless()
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
        let width: CGFloat = hasDetail || confirming ? 364 : 268
        let mid = width/2
        let h = hasDetail ? Self.textHeight(output.string,width:322,font:output.font!,maxHeight:156) : 0
        let below: CGFloat = confirming ? 42 : 0
        let showBadge = !taskLabel.isHidden && !confirming
        barY = hasDetail ? below+h+24 : showBadge ? 32 : 0
        if panel.isVisible, panel.frame.width > 0 {
            anchor = CGPoint(x:panel.frame.midX,y:panel.frame.maxY)
        }
        let y = barY
        panel.setContentSize(NSSize(width:width,height:y+44))
        bar.frame = NSRect(x:mid-124,y:y,width:248,height:38)
        closeButton.frame = NSRect(x:mid-134,y:y+22,width:22,height:22)
        stop.frame = NSRect(x:mid+90,y:y+4,width:30,height:30)
        microphone.frame = NSRect(x:mid+58,y:y+4,width:30,height:30)
        speak.frame = stop.frame
        setup.frame = NSRect(x:mid+40,y:y,width:78,height:38)
        input.frame = NSRect(x:mid-110,y:y+8,width:setup.isHidden ? 164 : 142,height:20)
        no.frame = NSRect(x:mid-94,y:4,width:90,height:34)
        yes.frame = NSRect(x:mid+4,y:4,width:90,height:34)
        detail.isHidden = !hasDetail
        scroll.isHidden = !hasDetail
        detail.frame = NSRect(x:4,y:0,width:width-8,height:below+h+18)
        scroll.frame = NSRect(x:14,y:below+9,width:width-28,height:h)
        if hasDetail { output.frame.size.width = scroll.contentSize.width }
        badge.isHidden = !showBadge || hasDetail
        taskLabel.isHidden = badge.isHidden
        let w = min(width-8,ceil(taskLabel.intrinsicContentSize.width)+24)
        badge.frame = NSRect(x:mid-w/2,y:0,width:w,height:26)
        taskLabel.frame = NSRect(x:mid-w/2+8,y:4,width:w-16,height:18)
        if panel.isVisible { position() }
    }

    func rememberAnswer(_ answer: String?) {
        // The compact panel is plain text. Leave code, reviews and pinned text alone.
        guard let answer, answer.contains("**"), !answer.contains("`") else {
            retainedAnswer = answer
            return
        }
        retainedAnswer = answer.replacingOccurrences(of:#"(?<![\w*])\*\*(\S(?:[^*\n]*?\S)?)\*\*(?![\w*])"#,
                                                     with:"$1",options:.regularExpression)
    }
    func showReviewMic(listening: Bool) {
        guard !microphone.isHidden else { return }
        microphone.image = NSImage(systemSymbolName:listening ? "mic.fill" : "mic.slash.fill",accessibilityDescription:nil)
        microphone.toolTip = listening ? "Speaking cancels this send" : "Microphone off during confirmation"
        microphone.setAccessibilityLabel(microphone.toolTip)
        microphone.imagePosition = .imageOnly
    }
    func requireExplicitReview(_ label: String) {
        guard confirming else { return }
        showReviewMic(listening:false)
        // Preserve a partially typed answer and the same decision.
        output.string = label + "\n\(Decision.explicitHint)"
        input.placeholderAttributedString = NSAttributedString(string:"Type yes or no",
            attributes:[.foregroundColor:NSColor.white,.font:input.font!])
        layoutBottomRow()
    }

    func beginCountdown(_ label: String, seconds: Int, at point: CGPoint?) {
        let target = point.map { Displays.toAppKit($0) }
        let area = target.flatMap { p in NSScreen.screens.first { $0.frame.contains(p) } }?.visibleFrame
            ?? panel.screen?.visibleFrame ?? NSScreen.screens[0].visibleFrame
        let p = target ?? CGPoint(x:panel.frame.midX,y:panel.frame.minY)
        let x = min(max(p.x-124,area.minX+6),area.maxX-254)
        let y = p.y-76 >= area.minY ? p.y-76 : min(p.y+12,area.maxY-70)
        reviewPanel.setFrameOrigin(CGPoint(x:x,y:y))
        sendCountdown.start(label,seconds:seconds)
        reviewPanel.orderFrontRegardless()
    }
    func endCountdown() {
        reviewPanel.orderOut(nil)
        sendCountdown.reset()
    }
    // Only active editing takes control. A parked question is independent
    // of the message in the target app and must survive the countdown.
    var canShowCountdown: Bool { !panel.isKeyWindow }
    func countdown(_ seconds: Int) -> Bool {
        guard reviewPanel.isVisible, reviewPanel.occlusionState.contains(.visible),
              canShowCountdown else { return false }
        sendCountdown.tick(seconds)
        return true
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
        microphone.imagePosition = .imageOnly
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
        if !active { retainedAnswer = nil }
        self.phase = phase
        self.active = active
        self.confirming = confirming
        let task = active ? (title ?? "").split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ") : ""
        shortStatus = phase == .acting ? message ?? task : task
        if phase == .thinking && task.isEmpty {
            shortStatus = message == "Working on your request…" ? "" : message ?? ""
        }
        taskLabel.stringValue = shortStatus
        taskLabel.toolTip = task.isEmpty ? nil : task
        taskLabel.setAccessibilityLabel(shortStatus.isEmpty ? nil : shortStatus)
        taskLabel.isHidden = shortStatus.isEmpty
        let answer = active && !confirming && !paused ? retainedAnswer : nil
        hasDetail = confirming || answer != nil || (message?.isEmpty == false && phase != .acting && phase != .thinking)
        // The field stays usable during work. A click into it takes control
        // first (Controller.handle), and a reveal during work never focuses it.
        input.isEnabled = true
        showingPrompt = phase == .listening && message == nil && answer == nil
        output.string = answer ?? message ?? ""
        showMicrophone(muted:microphoneMuted,confirming:confirming)
        // An approval always shows. A composer closed with "×" otherwise stays closed.
        if confirming { minimized = false }
        if paused { heading.stringValue = "Waiting for you" }
        output.scrollToBeginningOfDocument(nil)
        layoutBottomRow()
        let placeholder = confirming ? "Type yes or no" : paused ? "Waiting for you" :
            active && microphoneMuted == true ? "Mic muted" : active ? "Control computer" : "Type a request"
        input.placeholderAttributedString = NSAttributedString(string:placeholder,
            attributes:[.foregroundColor:NSColor.white.withAlphaComponent(0.94),.font:input.font!])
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
        guard let area = NSScreen.screens.first(where:{ $0.frame.contains(target) })?.visibleFrame else { return false }
        var moved = false
        for window in [note,panel,ball] where window.isVisible && window.frame.contains(target) {
            let x = target.x > area.midX ? area.minX+12 : area.maxX-window.frame.width-12
            let y = target.y > area.midY ? area.minY+12 : area.maxY-window.frame.height-12
            window.setFrameOrigin(CGPoint(x:x,y:y))
            if window === panel { anchor = CGPoint(x:window.frame.midX,y:window.frame.maxY) }
            moved = true
        }
        return moved
    }
    func controlInput(_ event: ObservedInput) -> Bool {
        if let x = event.x, let y = event.y {
            let point = Displays.toAppKit(.init(x:x,y:y))
            return (reviewPanel.isVisible && reviewPanel.frame.contains(point)) || (panel.isVisible && panel.frame.contains(point)) || (ball.isVisible && ball.frame.contains(point))
                || (note.isVisible && note.frame.contains(point))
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
    var views: [NSView] { [orb,panel.contentView!,note.contentView!] }
    func placeOrb(at point: CGPoint, remember: Bool = false) { ball.setFrameOrigin(point); position(); if remember { rememberPosition() } }
    func choose(_ approve: Bool) { (approve ? yes : no)?.performClick(nil) }
    // Submits the way Return in the field does.
    func enter(_ text: String) { input.stringValue = text; entered() }
    #endif
}
