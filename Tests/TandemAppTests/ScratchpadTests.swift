import AppKit
import Testing
import TandemSession
@testable import TandemApp

private let display = CGRect(x:0,y:64,width:1920,height:992)
private let large = CGSize(width:368,height:358)

private func rightCard(in area: CGRect, avoiding controls: [CGRect]) -> CGRect? {
    CardLayout.frame(large,in:area,avoiding:controls)
}

@Test func scratchpadAvoidsGrowingComposer() throws {
    let composer = CGRect(x:1556,y:120,width:364,height:224)
    let note = try #require(rightCard(in:display,avoiding:[composer]))
    #expect(display.contains(note))
    #expect(!note.intersects(composer))
}

@Test func scratchpadKeepsBothCardsOnRight() throws {
    let first = try #require(rightCard(in:display,avoiding:[]))
    let second = try #require(rightCard(in:display,avoiding:[first]))
    #expect(first.minX == second.minX)
    #expect(first.minY > second.maxY)
    #expect(display.contains(second))
}

@Test func scratchpadAvoidsWholeBatchAndReview() throws {
    let targets = [CGRect(x:1576,y:780,width:1,height:1),CGRect(x:1580,y:500,width:1,height:1)]
    let review = CGRect(x:1450,y:100,width:248,height:64)
    let orb = CGRect(x:1830,y:130,width:44,height:44)
    let controls = targets + [review,orb]
    let frame = try #require(rightCard(in:display,avoiding:controls))
    #expect(!controls.contains(where:frame.intersects))
    #expect(frame.size == large)
}

@Test func scratchpadCenterPrefersRealClearance() throws {
    let panel = CGRect(x:1152,y:496,width:268,height:76)
    let frame = try #require(CardLayout.frame(large,in:display,anchor:.center,avoiding:[panel]))
    #expect(CardLayout.actual(frame,in:display) == .center)
    #expect(panel.minX-frame.maxX == 8)
    let blocked = panel.offsetBy(dx:-20,dy:0)
    let other = try #require(CardLayout.frame(large,in:display,anchor:.center,avoiding:[blocked]))
    #expect(CardLayout.actual(other,in:display) != .center)
    #expect(!other.intersects(blocked))
}

@Test func scratchpadKeepsDragOnSecondDisplay() throws {
    let screen = CGRect(x:-1440,y:-120,width:1440,height:880)
    let point = CGPoint(x:-995,y:625)
    for height in [72,306] {
        let frame = try #require(CardLayout.frame(CGSize(width:368,height:height),in:screen,
                                                 anchor:.custom,drag:point,avoiding:[]))
        #expect(CGPoint(x:frame.minX,y:frame.maxY) == point)
        #expect(screen.contains(frame))
    }
}

@Test func scratchpadSmallScreenKeepsViewport() throws {
    let area = CGRect(x:0,y:0,width:640,height:480)
    let control = CGRect(x:110,y:10,width:364,height:256)
    let frame = try #require(rightCard(in:area,avoiding:[control]))
    #expect(frame.height >= 50 && frame.height < large.height)
    #expect(!frame.intersects(control))
    #expect(rightCard(in:area,avoiding:[area]) == nil)
}

// Construct and lay out native panels without ordering a window onto the desktop.
@MainActor @Test func scratchpadNonactivatingCardRendersOverflow() throws {
    _ = NSApplication.shared
    let card = NoteCard(id:"card1",anchor:.automatic)
    let panel = card.panel
    #expect(panel.styleMask.contains(.nonactivatingPanel))
    #expect(!panel.canBecomeKey && !panel.canBecomeMain && !panel.isVisible)
    let root = try #require(panel.contentView)
    let scroll = try #require(root.subviews.compactMap { $0 as? NSScrollView }.first)
    let text = try #require(scroll.documentView as? NSTextView)
    let close = try #require(root.subviews.compactMap { $0 as? NSButton }.first)
    var closed = 0
    card.dismiss = { closed += 1 }
    for lines in [2,128,1] {
        let content = (0..<lines).map { "Option \($0)" }.joined(separator:"\n")
        let size = card.size(content,in:display)
        let frame = try #require(CardLayout.frame(size,in:display,avoiding:[]))
        card.apply(frame,text:content)
        root.layoutSubtreeIfNeeded()
        let container = try #require(text.textContainer)
        let layout = try #require(text.layoutManager)
        layout.ensureLayout(for:container)
        #expect((layout.usedRect(for:container).height > scroll.contentSize.height) == (lines == 128))
        #expect(text.string == content && !text.isEditable)
        #expect(close.frame.maxY <= root.bounds.maxY && close.frame.minY >= 0)
        #expect(!close.frame.intersects(scroll.frame))
        #expect(!panel.isKeyWindow && !panel.isVisible)
    }
    _ = close.sendAction(close.action,to:close.target)
    #expect(closed == 1)
}

#if DEBUG
@MainActor @Test func scratchpadNativeLifecycleRetainsDraftAndSibling() throws {
    _ = NSApplication.shared
    let app = Controller()
    app.renderOffscreen = true
    let bubble = app.bubble
    app.update(.open,nil)
    app.update(.ready,nil)
    bubble.restoreDraft("Unsent request")
    let a = ScratchpadCommand.add(id:"a",text:"Criteria",anchor:.automatic)
    let b = ScratchpadCommand.add(id:"b",text:"Options",anchor:.automatic)
    try #require(bubble.scratchpad(a)?.count == 1)
    try #require(bubble.scratchpad(b)?.count == 2)
    app.update(.ready,nil)
    let first = try #require(bubble.views[2].window)
    let second = try #require(bubble.views[3].window)
    #expect(!first.isVisible && !second.isVisible)
    #expect(first.frame.minY > second.frame.maxY)
    let old = first.frame, oldSecond = second.frame
    #expect(bubble.scratchpad(.move(id:"b",anchor:.topRight)) == nil)
    #expect(first.frame == old && second.frame == oldSecond)
    let moved = try #require(bubble.scratchpad(.move(id:"b",anchor:.center)))
    #expect(moved.last?.anchor == .center)
    #expect(first.frame == old)
    let updated = try #require(bubble.scratchpad(.replace(id:"b",text:"Updated\noptions")))
    #expect(updated.map(\.text) == ["Criteria","Updated\noptions"])
    #expect(updated.last?.anchor == .center)
    let drag = CGPoint(x:old.minX-72,y:old.minY-8)
    first.setFrameOrigin(drag)
    bubble.windowDidMove(Notification(name:NSWindow.didMoveNotification,object:first))
    let top = first.frame.maxY
    let dragged = try #require(bubble.scratchpad(.replace(id:"a",text:"Longer\ncriteria")))
    #expect(dragged.first?.anchor == .custom)
    #expect(first.frame.minX == drag.x && first.frame.maxY == top)
    #expect(!bubble.editing && bubble.draft == "Unsent request")
    let close = try #require(bubble.views[2].subviews.compactMap { $0 as? NSButton }.first)
    _ = close.sendAction(close.action,to:close.target)
    #expect(bubble.scratchpad(.replace(id:"a",text:"Stale")) == nil)
    #expect(bubble.scratchpad(.status)?.map(\.id) == ["b"])
    app.stop()
    #expect(bubble.scratchpad(.status) == [])
}
#endif

#if DEBUG
@MainActor @Test func scratchpadManualDragReclaimsCompletedTarget() throws {
    _ = NSApplication.shared
    let bubble = Bubble()
    bubble.renderOffscreen = true
    try #require(bubble.scratchpad(.add(id:"a",text:"Keep me",anchor:.automatic))?.count == 1)
    let panel = try #require(bubble.views[2].window)
    let before = panel.frame
    let target = CGPoint(x:before.midX,y:before.midY)
    let quartz = CGPoint(x:target.x,y:CGDisplayBounds(CGMainDisplayID()).height-target.y)
    #expect(bubble.clear([quartz]))
    #expect(!panel.frame.contains(target))
    let dropped = before.offsetBy(dx:-20,dy:-8)
    panel.setFrameOrigin(dropped.origin)
    bubble.windowDidMove(Notification(name:NSWindow.didMoveNotification,object:panel))
    #expect(panel.frame == dropped)
    #expect(panel.frame.contains(target))
}
#endif

@MainActor @Test func scratchpadReflowsForExpandedReview() throws {
    _ = NSApplication.shared
    let area = CGRect(x:0,y:0,width:640,height:480)
    let compact = CGRect(x:186,y:426,width:268,height:44)
    let review = CGRect(x:138,y:204,width:364,height:266)
    let cards = ["a","b"].map { NoteCard(id:$0,anchor:.automatic) }
    let text = String(repeating:"Long detail\n",count:45)
    var controls = [compact]
    for card in cards {
        let frame = try #require(CardLayout.frame(card.size(text,in:area),in:area,avoiding:controls))
        card.apply(frame,text:text)
        controls.append(frame)
    }
    #expect(cards.map { $0.panel.frame.minY } == [148,0])
    let plan = CardLayout.reflow(cards,in:area,avoiding:[review])
    for (card,frame) in plan { card.apply(try #require(frame)) }
    let frames = cards.map { $0.panel.frame }
    #expect(!frames.contains(where:review.intersects))
    #expect(!frames[0].intersects(frames[1]))
    #expect(frames.allSatisfy { area.contains($0) && $0.height >= 50 })
    #expect(cards.allSatisfy { $0.text == text })
    #expect(CardLayout.reflow(cards,in:area,avoiding:[area]).allSatisfy { $0.1 == nil })
}
