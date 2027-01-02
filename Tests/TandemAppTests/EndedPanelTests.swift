import AppKit
import TandemCore
import TandemInput
import TandemLive
import TandemSession
import Testing
@testable import TandemApp

#if DEBUG
private final class NoInput: EventPoster {
    func post(_ event: OSEvent) throws { Issue.record("Unexpected input") }
}
private final class NoLog: SessionLog {
    func write(_ direction: String, _ event: [String:Any]) {}
    func safe(_ text: String) -> String { text }
}

// The real controller, session and panel. A press goes wherever that point on the screen leads.
@MainActor private final class Desk {
    let app = Controller()
    var starts = 0
    var root: NSView { app.bubble.views[1] }
    var panel: NSWindow { root.window! }
    var ball: NSWindow { app.bubble.views[0].window! }
    var buttons: [NSButton] { root.subviews.compactMap { $0 as? NSButton } }
    var field: NSTextField { root.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable }! }
    var text: String { ((root.subviews.compactMap { $0 as? NSScrollView }.first)!.documentView as! NSTextView).string }
    init() {
        app.renderOffscreen = true      // No system-wide Stop shortcut. The panel is shown by `settle`.
        app.bubble.start = { [weak self] in self?.starts += 1 }
        app.bubble.startVoice = { [weak self] in self?.starts += 1 }
    }
    func run() {
        let executor = TandemInput.Executor(testSink:NoInput())
        let loop = Loop(executor:executor,log:NoLog())
        app.attach(loop,executor:executor,voice:true)
        settle()
    }
    // What the controller does after every change outside a test.
    func settle() { app.bubble.show() }
    func button(_ title: String) -> NSButton { buttons.first { $0.title == title }! }
    func spot(_ b: NSButton) -> CGPoint {
        panel.convertPoint(toScreen:root.convert(CGPoint(x:b.frame.midX,y:b.frame.midY),to:nil))
    }
    func hit(_ point: CGPoint) -> NSView? {
        guard panel.isVisible, panel.frame.contains(point), let frame = root.superview else { return nil }
        return root.hitTest(frame.convert(panel.convertPoint(fromScreen:point),from:nil))
    }
    func press(_ point: CGPoint) {
        if let b = hit(point) as? NSButton, b.isEnabled { _ = b.sendAction(b.action,to:b.target) }
        else if ball.isVisible, ball.frame.contains(point) { app.bubble.start() }
        settle()
    }
    var isDot: Bool { !panel.isVisible && ball.isVisible }
    func done() { app.bubble.views.forEach { $0.window?.orderOut(nil) } }
}

// A credit failure while starting, between actions, during an action and with a parked question.
@MainActor @Test(arguments:["start","ready","action","thinking","question"])
func aFailedSessionClosesOnTheFirstPress(stage: String) async throws {
    _ = NSApplication.shared
    let d = Desk(); defer { d.done() }
    d.run()
    switch stage {
    case "ready": d.app.update(.ready,nil)
    case "action": d.app.update(.ready,nil); d.app.update(.action,"Clicking Save")
    case "thinking": d.app.update(.ready,nil); d.app.update(.request,"Working on your request…")
    case "question": d.app.update(.ready,nil); d.app.update(.confirm,"Allow changes?")
    default: break
    }
    d.settle()
    let stop = d.spot(d.button("Stop"))
    #expect(d.app.busy && d.hit(stop) === d.button("Stop"))
    await d.app.serve(NoLog()) { throw SessionIssue.quota }
    d.settle()
    // The reason shows once in an ended panel. Nothing still says a session is running.
    #expect(!d.app.busy && !d.app.hasSession && d.panel.isVisible)
    #expect(d.text.contains("credits or quota ran out") && d.field.placeholderAttributedString?.string == "Type a request")
    #expect(d.button("Stop").isHidden)
    // One way out, visible without the pointer over the panel, where Stop just was.
    #expect(!d.button("×").isHidden && d.hit(stop) === d.button("×"))
    d.press(stop)
    #expect(d.isDot && d.starts == 0)
    // A second quick press at the same place finds nothing to start, and nothing brings the panel back.
    d.press(stop)
    d.app.stop()
    d.settle()
    #expect(d.isDot && d.starts == 0)
}

// Stop pressed twice: the first ends the session, the second closes the panel.
@MainActor @Test func aSecondPressOnStopNeverStartsASession() throws {
    _ = NSApplication.shared
    let d = Desk(); defer { d.done() }
    d.run()
    d.app.update(.ready,nil)
    let stop = d.spot(d.button("Stop"))
    d.press(stop)
    #expect(!d.app.busy && d.panel.isVisible && d.starts == 0)
    d.press(stop)
    #expect(d.isDot && d.starts == 0)
}

// Working control: a normal end, then a normal start by voice, by typing and from the dot, each on the first press.
@MainActor @Test func anEndedPanelStillStartsWhenAsked() async throws {
    _ = NSApplication.shared
    let d = Desk(); defer { d.done() }
    var sent: [String] = []
    d.app.bubble.send = { sent.append($0) }
    d.run()
    d.app.update(.ready,nil)
    await d.app.serve(NoLog()) { "All done" }
    d.settle()
    #expect(!d.app.busy && d.panel.isVisible && d.field.placeholderAttributedString?.string == "Type a request")
    d.press(d.spot(d.button("Speak")))
    #expect(d.starts == 1)
    d.field.stringValue = "Write OAK"
    _ = d.field.sendAction(d.field.action,to:d.field.target)
    #expect(sent == ["Write OAK"])
    d.press(d.spot(d.button("×")))
    #expect(d.isDot && d.starts == 1)
    d.app.bubble.start()
    #expect(d.starts == 2)
    // The next session opens the panel with its own Stop, and × is back to showing only under the pointer.
    d.run()
    d.app.bubble.show(focus:true)
    #expect(d.app.busy && d.panel.isVisible && d.button("×").isHidden)
    let stop = d.spot(d.button("Stop"))
    #expect(d.hit(stop) === d.button("Stop"))
    d.app.stop()
}

// Every button takes a press over its whole face, in each state, size and draft length.
@MainActor @Test func nothingCoversAButton() throws {
    _ = NSApplication.shared
    let d = Desk(), bubble = d.app.bubble; defer { d.done() }
    let long = String(repeating:"A long line of made-up text. ",count:60), lines = String(repeating:"Line\n",count:40)
    bubble.show()
    var checked = 0
    for phase in Phase.allCases {
        for message in [nil,"Text",long,lines] as [String?] {
            for (active,confirming,paused,muted) in [(true,false,false,nil),(true,false,false,false),(true,false,true,true),
                                                     (true,true,false,false),(false,false,false,nil)] as [(Bool,Bool,Bool,Bool?)] {
                for draft in ["",long,lines] {
                    bubble.render(phase,message,confirming:confirming,active:active,paused:paused,microphoneMuted:muted,title:"Title")
                    d.field.stringValue = draft
                    bubble.hover(true)
                    for b in d.buttons where !b.isHidden {
                        let face = b.frame.insetBy(dx:1,dy:1)
                        for p in [CGPoint(x:face.midX,y:face.midY),CGPoint(x:face.minX,y:face.minY),CGPoint(x:face.maxX,y:face.minY),
                                  CGPoint(x:face.minX,y:face.maxY),CGPoint(x:face.maxX,y:face.maxY)] {
                            let found = d.hit(d.panel.convertPoint(toScreen:d.root.convert(p,to:nil)))
                            #expect(found === b,"\(phase) \(b.title) \(p) active=\(active) confirming=\(confirming)")
                            checked += 1
                        }
                        // The first click counts while another app is in front.
                        #expect(b.acceptsFirstMouse(for:nil),"\(b.title)")
                    }
                }
            }
        }
    }
    #expect(checked > 1_000)
    let areas = d.root.trackingAreas
    d.root.updateTrackingAreas()
    #expect(areas.count <= 1 && d.root.trackingAreas.contains { $0.options.contains(.activeAlways) })
}

// What the window test left behind: a panel drawn as running, with no session and no app behind its Stop.
@MainActor @Test func aPanelWithoutAControllerIgnoresStop() throws {
    _ = NSApplication.shared
    let bubble = Bubble()
    bubble.render(.listening,"Text",active:true)
    bubble.show()
    defer { bubble.views.forEach { $0.window?.orderOut(nil) } }
    let buttons = bubble.views[1].subviews.compactMap { $0 as? NSButton }
    let stop = try #require(buttons.first { $0.title == "Stop" }), close = try #require(buttons.first { $0.title == "×" })
    #expect(!stop.isHidden && close.isHidden)
    _ = stop.sendAction(stop.action,to:stop.target)
    #expect(bubble.views[1].window!.isVisible && !stop.isHidden)
}
#endif
