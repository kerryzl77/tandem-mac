import ClockSupport
import AppKit
import Testing
import TandemLive
import TandemInput
@testable import TandemApp

@Test func bubbleLifeCycle() {
    var s = SessionState()
    #expect(s.phase == .idle)
    for (event,phase) in [(SessionState.Event.open,Phase.thinking),(.ready,.listening),(.request,.thinking),
                          (.action,.acting),(.confirm,.waiting),(.yes,.acting),(.ready,.listening)] {
        s.apply(event)
        #expect(s.active && s.phase == phase)
    }
    s.apply(.pause)
    s.apply(.action)
    #expect(!s.active && s.paused && s.phase == .waiting)
    s.apply(.resume)
    #expect(s.active && !s.paused && s.phase == .listening)
    s.apply(.pause)
    s.apply(.stop)
    s.apply(.resume)
    #expect(!s.active && !s.paused && s.phase == .idle)
    s.apply(.open)
    s.apply(.fail)
    #expect(!s.active && !s.paused && s.phase == .error)
    s.apply(.stop)
    s.apply(.yes)
    #expect(!s.active && s.phase == .idle)
}

@Test func vaultRoundTrip() throws {
    // Exercise Security.framework without touching the login keychain.
    let url = URL(fileURLWithPath:".build").appendingPathComponent(UUID().uuidString+".keychain")
    let password = UUID().uuidString
    var store: SecKeychain?
    try #require(SecKeychainCreate(url.path,UInt32(password.utf8.count),password,false,nil,&store) == errSecSuccess)
    let isolated = try #require(store)
    defer { #expect(SecKeychainDelete(isolated) == errSecSuccess) }
    let vault = Vault(service:"dev.tandem.tests."+UUID().uuidString,isolated:isolated)
    #expect(try vault.read() == nil)
    let sample = UUID().uuidString
    try vault.save(sample)
    defer { try? vault.remove() }
    #expect(try vault.read() == sample)
    try vault.save("updated")
    #expect(try vault.read() == "updated")
    try vault.remove()
    #expect(try vault.read() == nil)
}

@Test @MainActor func confirmationDecisions() async {
    let clock = ManualClock()
    let decision = Decision(clock:clock)
    for answer in ["yes"," YES ","no","y","yes please","","okay"] {
        let pending = Task { await decision.ask() }
        while !decision.pending { await Task.yield() }
        decision.respond(answer)
        decision.resolve(true)
        let allowed = await pending.value
        #expect(allowed == (answer == "yes" || answer == " YES "))
    }
    let expiry = Task { await decision.ask() }
    while !decision.pending { await Task.yield() }
    clock.advance(.seconds(14))
    await Task.yield()
    #expect(decision.pending)
    clock.advance(.seconds(1))
    let expired = await expiry.value
    #expect(!expired && !decision.pending)
    let waiting = Task { await decision.ask() }
    while !decision.pending { await Task.yield() }
    waiting.cancel()
    let canceled = await waiting.value
    #expect(!canceled && !decision.pending)
    let stopped = Task { await decision.ask() }
    while !decision.pending { await Task.yield() }
    decision.resolve(false)
    decision.respond("yes")
    let afterStop = await stopped.value
    #expect(!afterStop)
}

@Test @MainActor func carbonRegistration() {
    _ = NSApplication.shared
    let shortcut = HotKey()
    #expect(shortcut.register(.controlShift))
    #expect(shortcut.register(.optionControl))
    var starts = 0, stops = 0
    shortcut.fire = { starts += 1 }
    shortcut.stop = { stops += 1 }
    #expect(shortcut.enableStop(true))
    let id = shortcut.stopID
    #expect(shortcut.dispatch(id))
    #expect(stops == 1 && starts == 0)
    shortcut.enableStop(false)
    #expect(!shortcut.dispatch(id))
    #expect(shortcut.enableStop(true))
    #expect(!shortcut.dispatch(id))
    #expect(shortcut.dispatch(UInt32(Shortcut.optionControl.rawValue + 1)))
    #expect(stops == 1 && starts == 1)
    shortcut.enableStop(false)
}

@Test @MainActor func sessionRedaction() throws {
    let url = URL(fileURLWithPath:".build").appendingPathComponent(UUID().uuidString+".jsonl")
    defer { try? FileManager.default.removeItem(at:url) }
    let secret = UUID().uuidString
    let log = try EventLog(url:url,secret:secret)
    log.write("local",["type":"request","text":"Test "+secret,
                       "nested":[["type":"audio.delta","delta":"AAAA"],["image_url":"data:image/jpeg;base64,BBBB"]]])
    let data = try String(contentsOf:url,encoding:.utf8)
    #expect(data.contains("[redacted]") && data.contains("bytes"))
    #expect(!data.contains(secret) && !data.contains("AAAA") && !data.contains("BBBB"))
}

@Test func startShortcutOnlyMatchesSelectedModifiers() {
    var input = ObservedInput(kind:.keyDown,keyCode:49,time:0)
    input.flags = Keys.flags(for:["control"])
    #expect(Shortcut.control.matches(input))
    #expect(!Shortcut.controlShift.matches(input))
    input.flags = Keys.flags(for:["control","shift"])
    #expect(!Shortcut.control.matches(input))
    #expect(Shortcut.controlShift.matches(input))
    input.flags = Keys.flags(for:["control","option"])
    #expect(Shortcut.optionControl.matches(input))
}

@Test @MainActor func movePanelAwayFromPointer() {
    let area = CGRect(x:-1280,y:0,width:1280,height:800)
    for point in [CGPoint(x:-365,y:142),CGPoint(x:-1120,y:725)] {
        let origin = Bubble.clearOrigin(for:point,in:area)
        #expect(area.contains(origin))
        #expect(abs(point.y - origin.y) > 190)
    }
}

@Test @MainActor func confirmationClicksAndTypedAnswers() async {
    let decision = Decision()
    for answer in [true,false] {
        for typed in [true,false] {
            let result = Task { await decision.ask() }
            while !decision.pending { await Task.yield() }
            if typed { decision.respond(answer ? "yes" : "no") }
            else { decision.resolve(answer,source:.button) }
            #expect(await result.value == answer)
        }
    }
}

#if DEBUG
@Test @MainActor func bubbleMicControls() throws {
    _ = NSApplication.shared
    let bubble = Bubble()
    let panel = bubble.views[1]
    let buttons = panel.subviews.compactMap { $0 as? NSButton }
    let mute = try #require(buttons.first { $0.title == "Mute" })
    #expect(mute.isHidden)
    var presses = 0
    bubble.toggleMic = { presses += 1 }
    bubble.render(.listening,nil,active:true,microphoneMuted:false)
    #expect(!mute.isHidden && mute.isEnabled)
    // Dispatch the button target without blocking the main actor for click animation.
    let dispatched = mute.sendAction(mute.action,to:mute.target)
    #expect(dispatched)
    #expect(presses == 1)
    bubble.showMicrophone(muted:true,confirming:false)
    #expect(mute.title == "Unmute")
    let outputs = panel.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
    let output = try #require(outputs.first)
    #expect(output.string.contains("Unmute"))
    #expect(output.string.contains("Screen sharing continues"))
    #expect(mute.imagePosition == .imageOnly)
    #expect(try #require(mute.image).size.width <= mute.frame.width)
    #expect(panel.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Mic muted" })
    for other in buttons where other !== mute && !other.isHidden {
        #expect(!other.frame.intersects(mute.frame))
    }
    // A typed follow-up during a muted voice session retains the mic control.
    for phase in [Phase.thinking,.acting,.listening] {
        bubble.render(phase,"Result",active:true,microphoneMuted:true)
        #expect(!mute.isHidden && mute.isEnabled && mute.title == "Unmute")
    }
    bubble.showMicrophone(muted:false,confirming:false)
    #expect(mute.title == "Mute" && output.string == "Result")
    bubble.render(.waiting,"1 to 20",active:true,paused:true,microphoneMuted:true)
    #expect(!mute.isHidden && mute.isEnabled && mute.title == "Unmute")
    #expect(buttons.contains { !$0.isHidden && $0.title == "Stop" && $0.isEnabled })
    #expect(!buttons.contains { !$0.isHidden && ["Yes","No"].contains($0.title) })
    // × shows only under the pointer. It hides the composer and tells the app to end the session.
    #expect(!buttons.contains { $0.title == "×" && !$0.isHidden })
    bubble.hover(true)
    let close = try #require(buttons.first { $0.title == "×" && !$0.isHidden })
    var stopped = false, closed = 0
    bubble.cancel = { _ in stopped = true }
    bubble.close = { closed += 1 }
    #expect(close.sendAction(close.action,to:close.target))
    #expect(!stopped && closed == 1 && bubble.minimized && output.string == "1 to 20")
    bubble.show(focus:true)
    // A card leaves the microphone as it is. The button says what it would do and waits for the card.
    bubble.render(.waiting,"Send?",confirming:true,active:true,microphoneMuted:true)
    #expect(mute.title == "Unmute" && !mute.isEnabled && mute.toolTip == "Microphone muted")
    bubble.render(.waiting,"Send?",confirming:true,active:true,microphoneMuted:false)
    #expect(mute.title == "Mute" && !mute.isEnabled && mute.toolTip == "Microphone on")
    #expect(buttons.contains { !$0.isHidden && $0.title == "Stop" && $0.isEnabled })
    for message: String? in [nil,"Typed result"] {
        bubble.render(.listening,message,active:true)
        #expect(mute.isHidden)
        #expect(output.string == (message ?? "Voice is off. Type a request."))
        #expect(panel.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Text only" })
        #expect(bubble.views[0].toolTip == "Tandem • Text only")
    }
}
#endif

@Test func actingYieldsToKeyboardAndKeepsStopShortcuts() {
    var keys = PanelKeys()
    let esc = ObservedInput(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:1)
    let flags = ObservedInput(kind:.flagsChanged,time:1)
    let up = ObservedInput(kind:.keyUp,keyCode:Keys.codes["return"],time:1)
    for e in [esc,flags,up] {
        #expect(keys.stopReason(e) == nil)
        #expect(keys.mustYield(e,phase:.acting))
        #expect(!keys.mustYield(e,phase:.waiting))
    }
    var again = esc
    again.time = 1.8
    #expect(keys.stopReason(again) == "Stopped by double Escape")
    var period = ObservedInput(kind:.keyDown,keyCode:Keys.codes["."],time:3)
    period.flags = Keys.flags(for:["cmd","shift"])
    #expect(keys.stopReason(period) == "Stopped by ⌘⇧.")
    let down = ObservedInput(kind:.keyDown,keyCode:Keys.codes["return"],time:4)
    #expect(keys.decisionReturn(down,inPanel:true) == false)
    #expect(keys.holdForReturnRelease("yes") == true)
    #expect(keys.decisionReturn(up,inPanel:false) == true)
    #expect(keys.decisionReturn(up,inPanel:false) == false)
}

@Test @MainActor func temporaryKeyLivesOnlyInThisApp() throws {
    _ = NSApplication.shared
    var reads = 0, writes = 0
    let credentials = AppCredentials(contains:{ false },read:{ reads += 1; return nil },write:{ _ in writes += 1 })
    let welcome = Welcome(credentials:credentials)
    let sample = UUID().uuidString
    welcome.key.stringValue = sample
    welcome.completeTest(sample,code:200)
    #expect(welcome.temporaryButton.isEnabled)
    welcome.useTemporary()
    #expect(welcome.key.stringValue.isEmpty && welcome.doneButton.isEnabled)
    #expect(!welcome.saveButton.isEnabled && !welcome.temporaryButton.isEnabled)
    #expect(welcome.storageStatus.stringValue == "Using key for this session, not saved.")
    #expect(try credentials.current() == sample)
    #expect(try credentials.current() == sample)
    #expect(reads == 0 && writes == 0)
    #expect(!UserDefaults.standard.dictionaryRepresentation().values.contains { ($0 as? String) == sample })
    credentials.forget()
    #expect(!credentials.available && !credentials.usingTemporary)
}

@Test @MainActor func rejectedOrChangedKeyCannotBeUsed() {
    _ = NSApplication.shared
    let credentials = AppCredentials(contains:{false},write:{_ in Issue.record("Unexpected write")})
    let welcome = Welcome(credentials:credentials)
    let sample = UUID().uuidString
    welcome.key.stringValue = sample
    welcome.completeTest(sample,code:401)
    #expect(welcome.status.stringValue == "Key rejected (HTTP 401).")
    #expect(!welcome.temporaryButton.isEnabled && !welcome.saveButton.isEnabled)
    welcome.save()
    welcome.useTemporary()
    #expect(!credentials.available)
    welcome.completeTest(sample,code:200)
    welcome.key.stringValue = UUID().uuidString
    welcome.controlTextDidChange(Notification(name:NSText.didChangeNotification))
    #expect(!welcome.temporaryButton.isEnabled)
    welcome.completeTest(sample,code:200)
    welcome.useTemporary()
    #expect(!credentials.available)
}

@Test @MainActor func launchWithoutStoredKey() {
    _ = NSApplication.shared
    #expect(Welcome.required(welcomed:true,hasKey:false,permissionsReady:true))
    #expect(!Welcome.required(welcomed:true,hasKey:true,permissionsReady:true))
    let welcome = Welcome(credentials:AppCredentials(contains:{false},read:{ Issue.record("Unexpected read"); return nil }))
    #expect(welcome.storageStatus.stringValue.contains("An API key is needed"))
    #expect(welcome.window.collectionBehavior.contains(.moveToActiveSpace))
    #expect(welcome.window.collectionBehavior.contains(.fullScreenAuxiliary))
    #expect(welcome.window.initialFirstResponder === welcome.key)
    #expect(welcome.key.nextKeyView === welcome.testButton)
    #expect(welcome.doneButton.nextKeyView === welcome.key)
    #expect(welcome.key.usesSingleLineMode && !welcome.window.isRestorable)
}

@MainActor @Test(arguments:[OSStatus(-25293),OSStatus(-25308),OSStatus(-50)])
func refusedSaveStopsWithOriginalStatus(_ code: OSStatus) throws {
    _ = NSApplication.shared
    var attempts = 0
    let credentials = AppCredentials(contains:{false},write:{ _ in
        attempts += 1
        throw Vault.Status(code:code)
    })
    let welcome = Welcome(credentials:credentials)
    let sample = UUID().uuidString
    welcome.key.stringValue = sample
    welcome.completeTest(sample,code:200)
    welcome.save()
    let message = "Your Mac's login keychain refused the save, code \(code)"
    #expect(welcome.storageStatus.stringValue == message)
    #expect(welcome.saveFailed && !welcome.doneButton.isEnabled)
    welcome.completeTest(sample,code:200)
    #expect(welcome.storageStatus.stringValue == message)
    #expect(welcome.temporaryButton.isEnabled)
    #expect(!welcome.storageStatus.frame.intersects(welcome.temporaryButton.frame))
    #expect(!welcome.storageStatus.frame.intersects(welcome.status.frame))
    welcome.useTemporary()
    #expect(!welcome.saveFailed && welcome.doneButton.isEnabled)
    #expect(try credentials.current() == sample)
    #expect(attempts == 1)
}

@Test @MainActor func explicitSavePersistsOnlyVerifiedValue() throws {
    _ = NSApplication.shared
    var stored: String?
    let credentials = AppCredentials(contains:{stored != nil},read:{stored},write:{stored = $0})
    let welcome = Welcome(credentials:credentials)
    let value = UUID().uuidString
    welcome.key.stringValue = value
    welcome.completeTest(value,code:200)
    #expect(stored == nil)
    welcome.save()
    #expect(welcome.storageStatus.stringValue == "Saved in Keychain.")
    #expect(welcome.key.stringValue.isEmpty && !credentials.usingTemporary)
    #expect(try credentials.current() == value)
}

@Test @MainActor func welcomeSecureShortcuts() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    let window = welcome.window
    let field = welcome.key
    field.stringValue = "replace"
    try #require(window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor() as? NSTextView)
    editor.setSelectedRange(NSRange(location:2,length:0))
    func command(_ letter: String, _ code: UInt16) throws -> Bool {
        let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,
                timestamp:0,windowNumber:window.windowNumber,context:nil,characters:letter,
                charactersIgnoringModifiers:letter,isARepeat:false,keyCode:code))
        return window.performKeyEquivalent(with:event)
    }
    #expect(try command("a",0))
    #expect(editor.selectedRange() == NSRange(location:0,length:7))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let sample = UUID().uuidString
    try #require(board.setString(sample,forType:.string))
    window.pasteText = { target in
        #expect(target === editor)
        #expect(target.readSelection(from:board,type:.string))
    }
    #expect(try command("v",9))
    #expect(editor.string == sample)
}

@Test @MainActor func welcomeExplainsPendingInputAfterAccessibilityGrant() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    let root = try #require(welcome.window.contentView)
    let controls = root.subviews + root.subviews.flatMap(\.subviews)
    let labels = controls.compactMap { $0 as? NSTextField }.filter { !($0 is NSSecureTextField) }
    let buttons = controls.compactMap { $0 as? NSButton }
    for (trusted,post,listen,expected) in [
        (false,false,false,InputAccess.needsTrust), (false,true,true,.needsTrust),
        (true,false,false,.postingPending), (true,false,true,.postingPending),
        (true,true,false,.listeningPending), (true,true,true,.ready)
    ] {
        let input = InputAccess(trusted:trusted,canPost:post,canListen:listen)
        #expect(input == expected)
        welcome.checkDesktop = { (true,input) }
        welcome.windowDidResignKey(Notification(name:NSWindow.didResignKeyNotification))
        welcome.refreshForFocus()
        let monitoring = expected == .listeningPending
        let title = monitoring ? "Input Monitoring" : "Accessibility"
        #expect(input.pane == (monitoring ? "ListenEvent" : "Accessibility"))
        #expect(labels.contains { $0.stringValue == title })
        #expect(buttons.contains { $0.accessibilityLabel() == "Open Settings for " + title })
        let pending = monitoring || expected == .postingPending
        #expect(labels.contains { $0.stringValue == "Reopen app" } == pending)
        #expect(labels.contains { $0.stringValue.hasPrefix("Accessibility is on.") } == pending)
    }
}

@Test @MainActor func welcomeTraversalSkipsUnavailableButtons() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    let window = welcome.window
    try #require(window.makeFirstResponder(welcome.key))
    window.moveFocus(backward:false)
    #expect(window.firstResponder === welcome.testButton)
    window.moveFocus(backward:false)
    #expect((window.firstResponder as? NSButton)?.title == "Open Settings")
    window.moveFocus(backward:true)
    #expect(window.firstResponder === welcome.testButton)
    let sample = UUID().uuidString
    welcome.key.stringValue = sample
    welcome.completeTest(sample,code:200)
    window.moveFocus(backward:false)
    #expect(window.firstResponder === welcome.saveButton)
    window.moveFocus(backward:false)
    #expect(window.firstResponder === welcome.temporaryButton)
    let gate = try #require(window.contentView?.subviews.compactMap { $0 as? NSTextField }
        .first { $0.stringValue.contains("Gatekeeper") })
    #expect(gate.stringValue.contains("Screen Recording") && gate.stringValue.contains("Accessibility"))
    #expect(gate.intrinsicContentSize.width <= gate.bounds.width)
    let lines = Welcome.permissionHint(ready:false).split(separator:"\n")
    try #require(lines.count == 2)
    #expect(lines[0].contains("Microphone") && lines[0].contains("off and on") && !lines[0].contains("−"))
    #expect(lines[1].contains("remove only Tandem") && lines[1].contains("−") && lines[1].contains("+"))
    let hint = try #require(window.contentView?.subviews.compactMap { $0 as? NSTextField }
        .first { $0.maximumNumberOfLines == 3 })
    hint.stringValue = Welcome.permissionHint(ready:false)
    let size = try #require(hint.cell?.cellSize(forBounds:NSRect(x:0,y:0,width:hint.bounds.width,height:500)))
    #expect(size.height <= hint.bounds.height)
    #expect(Welcome.permissionHint(ready:true).contains("Right-click"))
}

@Test @MainActor func panelSelectionAndMenu() throws {
    _ = NSApplication.shared
    let bubble = Bubble()
    let menu = NSMenu()
    menu.addItem(withTitle:"Stop",action:nil,keyEquivalent:"")
    bubble.controlMenu = menu
    #expect(bubble.controlMenu === menu)
    let window = Panel(width:300,height:100)
    let field = NSTextField(frame:NSRect(x:0,y:0,width:240,height:24))
    field.stringValue = "hello"
    window.contentView?.addSubview(field)
    try #require(window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor() as? NSTextView)
    editor.setSelectedRange(NSRange(location:2,length:0))
    let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,
            timestamp:0,windowNumber:window.windowNumber,context:nil,characters:"a",
            charactersIgnoringModifiers:"a",isARepeat:false,keyCode:0))
    #expect(window.performKeyEquivalent(with:event))
    #expect(editor.selectedRange() == NSRange(location:0,length:5))
}

#if DEBUG
@Test @MainActor func stopShortcutDeliveredDirectlyToBubble() throws {
    _ = NSApplication.shared
    let bubble = Bubble()
    var stops = 0
    bubble.cancel = { reason in
        #expect(reason == "Stopped by ⌘⇧.")
        stops += 1
    }
    let panel = try #require(bubble.views[1].window as? Panel)
    func period(_ modifiers: NSEvent.ModifierFlags, repeated: Bool = false) throws -> Bool {
        let event = try #require(NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:modifiers,
            timestamp:0, windowNumber:panel.windowNumber, context:nil, characters:">",
            charactersIgnoringModifiers:">", isARepeat:repeated, keyCode:47))
        return panel.performKeyEquivalent(with:event)
    }
    bubble.render(.listening,"Ready",active:true)
    _ = try period(.command)
    _ = try period(.shift)
    _ = try period([.command,.shift],repeated:true)
    #expect(stops == 0)
    #expect(try period([.command,.shift]))
    #expect(stops == 1)
    bubble.render(.waiting,"Send?",confirming:true,active:true)
    #expect(try period([.command,.shift]))
    #expect(stops == 2)
    bubble.render(.idle,"Stopped")
    _ = try period([.command,.shift])
    #expect(stops == 2)
}
#endif

@Test func takeoverRequiresRelease() {
    var input = PhysicalInput()
    input.observe(.init(kind:.mouseMove,time:1))
    input.observe(.init(kind:.mouseDown,userData:InputTag.value,time:1))
    #expect(input.released)
    input.observe(.init(kind:.keyDown,keyCode:7,time:2))
    #expect(!input.released)
    input.observe(.init(kind:.mouseDrag,time:3))
    input.observe(.init(kind:.keyUp,keyCode:7,time:6))
    #expect(!input.released)
    input.observe(.init(kind:.mouseUp,time:9))
    #expect(input.released)
    var shift = ObservedInput(kind:.flagsChanged,time:11)
    shift.flags = Keys.flags(for:["shift"])
    input.observe(shift)
    #expect(!input.released)
    input.observe(.init(kind:.flagsChanged,time:14))
    #expect(input.released)
}

#if DEBUG
@MainActor @Test func voiceCheckRequiresWholeValue() {
    for answer in ["4", "Four.", "Four!", "Two plus two equals 4."] {
        #expect(AppTest.voiceAnswerMatches(answer))
    }
    for answer in ["14", "4.5", "forty", "fourteen", "4,000", "1.4", "-4", "4th", "4:20", "4 or 5", "not 4, it’s 5", "5 or 4", "four or five"] {
        #expect(!AppTest.voiceAnswerMatches(answer))
    }
}
#endif
