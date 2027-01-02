import AppKit
import TandemCore
import TandemSession
import Testing
@testable import TandemApp

#if DEBUG
// The composer panel, checked offscreen with made-up text. No real input.
@MainActor private struct Composer {
    var bubble = Bubble(preferences:UserDefaults(suiteName:"composer-tests-\(UUID().uuidString)")!)
    var root: NSView { bubble.views[1] }
    var panel: NSWindow { root.window! }
    var buttons: [NSButton] { root.subviews.compactMap { $0 as? NSButton } }
    var visible: [NSButton] { buttons.filter { !$0.isHidden } }
    var field: NSTextField { root.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable }! }
    func button(_ label: String) -> NSButton? { buttons.first { $0.accessibilityLabel() == label } }
    func shown(_ label: String) -> Bool { visible.contains { $0.accessibilityLabel() == label } }
    // Return in an NSTextField sends the field's action. This does the same.
    func pressReturn(_ text: String) { field.stringValue = text; _ = field.sendAction(field.action,to:field.target) }
    func click(_ b: NSButton) { _ = b.sendAction(b.action,to:b.target) }
    var texts: [String] { root.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && !$0.isEditable }.map(\.stringValue) }
    func done() { bubble.views.forEach { $0.window?.orderOut(nil) } }
}

@MainActor @Test func composerHasNoGoButtonInAnyState() {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    func check() { #expect(!c.buttons.contains { $0.title == "Go" }) }
    check()
    c.bubble.showUnconfigured {}
    check()
    for phase in Phase.allCases {
        c.bubble.render(phase,"Text",confirming:phase == .waiting,active:phase != .idle && phase != .error,microphoneMuted:false)
        check()
    }
    c.bubble.render(.waiting,"Paused",active:true,paused:true,microphoneMuted:true)
    check()
}

@MainActor @Test func returnSendsOnceAndKeepsARefusedDraft() {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var sent: [String] = [], open = false
    c.bubble.send = { sent.append($0) }
    c.bubble.accepts = { open }
    c.pressReturn("Write OAK")
    #expect(sent.isEmpty && c.field.stringValue == "Write OAK" && c.bubble.draft == "Write OAK")
    open = true
    c.pressReturn("Write OAK")
    #expect(sent == ["Write OAK"] && c.field.stringValue.isEmpty)
    c.pressReturn("   ")
    #expect(sent == ["Write OAK"])
    // The test helper submits the way Return does.
    c.bubble.enter("Write PINE")
    #expect(sent == ["Write OAK","Write PINE"] && c.field.stringValue.isEmpty)
}

@MainActor @Test func idleShowsMicAndNoStop() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var voice = 0, starts = 0
    c.bubble.startVoice = { voice += 1 }
    c.bubble.start = { starts += 1 }
    c.bubble.render(.idle,"Ready when you are.")
    let speak = try #require(c.button("Speak to Tandem"))
    #expect(!speak.isHidden && speak.isEnabled)
    #expect(!c.shown("Stop Tandem") && !c.shown("Mute microphone"))
    #expect(!c.visible.contains { ["Stop","Close"].contains($0.title) })
    c.click(speak)
    #expect(voice == 1 && starts == 0)
    // A stopped session returns to the same idle composer.
    c.bubble.render(.listening,nil,active:true,microphoneMuted:false)
    c.bubble.render(.idle,"Stopped")
    #expect(c.shown("Speak to Tandem") && !c.shown("Stop Tandem"))
}

@MainActor @Test func listeningAndWorkingShowSquareStop() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    for phase in [Phase.listening,.thinking,.acting] {
        c.bubble.render(phase,"Text",active:true,microphoneMuted:false)
        let stop = try #require(c.button("Stop Tandem"))
        #expect(!stop.isHidden && stop.isEnabled)
        #expect(stop.imagePosition == .imageOnly && stop.image != nil)
        #expect(c.shown("Mute microphone") && !c.shown("Speak to Tandem"))
        // Text-only sessions have no mic toggle.
        c.bubble.render(phase,"Text",active:true)
        #expect(c.shown("Stop Tandem") && c.visible.allSatisfy { !$0.title.hasPrefix("Mute") && !$0.title.hasPrefix("Unmute") })
        #expect(!c.shown("Speak to Tandem"))
    }
}

@MainActor @Test func closeAppearsOnHoverAndEndsTheSession() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var closes = 0, cancels = 0
    c.bubble.close = { closes += 1 }
    c.bubble.cancel = { _ in cancels += 1 }
    c.bubble.render(.acting,"Text",active:true,microphoneMuted:false)
    c.bubble.show()
    let close = try #require(c.button("Close and stop"))
    #expect(close.title == "×" && close.isHidden && c.panel.isVisible)
    c.bubble.hover(true)
    #expect(!close.isHidden)
    c.bubble.hover(false)
    #expect(close.isHidden)
    c.bubble.hover(true)
    c.click(close)
    #expect(closes == 1 && cancels == 0 && !c.panel.isVisible)
    // The stop that follows re-renders and shows; the composer stays closed.
    c.bubble.render(.idle,"Stopped")
    c.bubble.show()
    #expect(!c.panel.isVisible)
    // A deliberate open brings it back. With no session running the close control stays visible,
    // and a running one hides it again.
    c.bubble.show(focus:true)
    #expect(c.panel.isVisible && !close.isHidden)
    c.bubble.render(.listening,nil,active:true,microphoneMuted:false)
    #expect(close.isHidden)
}

@MainActor @Test func squareStopsAndLeavesTheComposerOpen() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var reasons: [String] = [], closes = 0
    c.bubble.cancel = { reasons.append($0) }
    c.bubble.close = { closes += 1 }
    c.bubble.render(.acting,"Text",active:true,microphoneMuted:false)
    c.bubble.show()
    c.click(try #require(c.button("Stop Tandem")))
    #expect(reasons == ["Stopped"] && closes == 0 && c.panel.isVisible && !c.bubble.minimized)
    c.bubble.render(.idle,"Stopped by request.")
    c.bubble.show()
    #expect(c.panel.isVisible && c.field.isEnabled && c.shown("Speak to Tandem"))
}

@MainActor @Test func approvalShowsYesNoAndADisabledMic() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var answers: [Bool] = [], sent: [String] = []
    c.bubble.answer = { answers.append($0) }
    c.bubble.send = { sent.append($0) }
    c.bubble.render(.waiting,"Send?",confirming:true,active:true,microphoneMuted:false)
    #expect(Set(c.visible.map(\.title)) == ["Yes","No","Mute","Stop"])
    let mic = try #require(c.button("Microphone on"))
    #expect(!mic.isHidden && !mic.isEnabled && mic.toolTip == "Microphone on")
    c.bubble.showMicrophone(muted:true,confirming:true)
    #expect(mic.toolTip == "Microphone muted" && mic.accessibilityLabel() == "Microphone muted")
    #expect(!c.shown("Speak to Tandem"))
    c.bubble.choose(true)
    c.bubble.choose(false)
    #expect(answers == [true,false])
    c.pressReturn("yes")
    #expect(sent == ["yes"])
}

@MainActor @Test func taskTitleShowsWhileWorkingAndClearsAtIdle() {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    c.bubble.render(.acting,"Clicking Save",active:true,title:"Write CEDAR, wait, then MAPLE")
    #expect(c.texts.contains("Clicking Save"))
    c.bubble.render(.thinking,"Working on your request…",active:true,title:"Write CEDAR, wait, then MAPLE")
    #expect(c.texts.contains("Write CEDAR, wait, then MAPLE"))
    c.bubble.render(.idle,"Stopped",title:"Write CEDAR, wait, then MAPLE")
    #expect(!c.texts.contains("Write CEDAR, wait, then MAPLE"))
    c.bubble.render(.acting,"Clicking",active:true)
    #expect(!c.texts.contains("Write CEDAR, wait, then MAPLE"))
}

@MainActor @Test func unconfiguredShowsSetupAndReturnTriggersIt() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    var setups = 0, sent = 0
    c.bubble.send = { _ in sent += 1 }
    c.bubble.showUnconfigured { setups += 1 }
    let setup = try #require(c.visible.first { $0.title == "Setup" })
    c.pressReturn("")
    #expect(setups == 1 && sent == 0)
    c.click(setup)
    #expect(setups == 2)
    c.bubble.render(.idle,"Ready when you are.")
    #expect(!c.visible.contains { $0.title == "Setup" })
    c.pressReturn("Hello")
    #expect(setups == 2 && sent == 1)
}

@MainActor @Test func composerControlsHaveScreenReaderLabels() throws {
    _ = NSApplication.shared
    let c = Composer(); defer { c.done() }
    #expect(c.field.accessibilityLabel() == "Talk or type")
    c.bubble.render(.listening,nil,active:true,microphoneMuted:false)
    c.bubble.hover(true)
    for label in ["Stop Tandem","Mute microphone","Close and stop"] { #expect(c.shown(label)) }
    c.bubble.render(.waiting,"Send?",confirming:true,active:true,microphoneMuted:false)
    for label in ["Approve","Decline"] { #expect(c.shown(label)) }
    for b in c.buttons { #expect(!(b.accessibilityLabel() ?? "").isEmpty) }
}

// Permission says nothing about whether a microphone is plugged in.
@MainActor @Test func aMacWithoutAMicrophoneSaysSoAndStillTakesTyping() throws {
    _ = NSApplication.shared
    let app = Controller(), c = Composer(bubble:app.bubble)
    defer { c.done() }
    app.credentials.useUntilQuit("offline")
    app.hasMicrophone = { false }
    var setups = 0, sent: [String] = []
    app.needsSetup = { setups += 1 }
    c.bubble.send = { sent.append($0) }
    func message() -> String? {
        let scroll = c.root.subviews.compactMap { $0 as? NSScrollView }.first
        return (scroll?.documentView as? NSTextView)?.string
    }
    // Each start stops before any permission check, capture or connection.
    let starts: [() -> Void] = [{ app.open(control:.bubble) },{ app.open(control:.shortcut) },
                                { app.open(control:.menu) },{ c.click(c.button("Speak to Tandem")!) }]
    for start in starts {
        c.click(try #require(c.button("Close and stop")))
        #expect(!c.panel.isVisible)
        c.field.stringValue = "Write BIRCH"
        start()
        #expect(!app.busy && setups == 0 && c.panel.isVisible)
        #expect(message()?.contains("No microphone is connected") == true)
        #expect(c.bubble.draft == "Write BIRCH")
    }
    _ = c.field.sendAction(c.field.action,to:c.field.target)
    #expect(sent == ["Write BIRCH"] && c.field.stringValue.isEmpty)
    #expect(try app.startsWithMicrophone(.textField) == false)
    app.hasMicrophone = { true }
    app.microphoneAllowed = { false }
    #expect(try app.startsWithMicrophone(.textField) == false)
    app.open(control:.bubble)
    #expect(!app.busy && setups == 0 && c.panel.isVisible)
    #expect(message()?.contains("Microphone access is off") == true)
    app.microphoneAllowed = { true }
    #expect(try app.startsWithMicrophone(.textField) && app.startsWithMicrophone(.bubble))
}

@MainActor @Test func aFailedStartKeepsTheNewestWords() {
    _ = NSApplication.shared
    let app = Controller(), c = Composer(bubble:app.bubble)
    app.renderOffscreen = true
    defer { c.done() }
    app.credentials.useUntilQuit("offline")
    app.hasMicrophone = { false }
    // A request sent while the old session closed fails to start. Newer typing wins.
    c.field.stringValue = "Newer draft"
    app.open("Older request",control:.bubble)
    #expect(c.bubble.draft == "Newer draft")
    c.field.stringValue = ""
    app.open("Older request",control:.bubble)
    #expect(c.bubble.draft == "Older request")
}
@MainActor @Test func lateKeychainResponseCannotRestartAfterStop() async throws {
    _ = NSApplication.shared
    let app = Controller(), c = Composer(bubble:app.bubble)
    app.renderOffscreen = true
    defer { c.done() }
    var reply: CheckedContinuation<String?,Never>?
    var starts = 0
    app.waitForKey(initial:"Check this draft",read:{
        await withCheckedContinuation { reply = $0 }
    },start:{ _ in starts += 1 })
    for _ in 0..<1000 where reply == nil { await Task.yield() }
    let pending = try #require(reply)
    #expect(app.busy)
    c.pressReturn("Newer words")
    #expect(c.field.stringValue == "Newer words")
    c.field.stringValue = ""
    app.stop()
    #expect(!app.busy)
    #expect(c.bubble.draft == "Check this draft")
    pending.resume(returning:"fixture")
    for _ in 0..<20 { await Task.yield() }
    #expect(!app.busy && starts == 0)
    app.waitForKey(initial:nil,read:{ throw Vault.Status(code:-128) },start:{ _ in starts += 1 })
    for _ in 0..<1000 where app.busy { await Task.yield() }
    #expect(!app.busy && starts == 0)
    #expect(SessionNotice.failure(Vault.Status(code:-128)).contains("Keychain"))
}
#endif
