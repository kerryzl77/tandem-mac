import ApplicationServices
import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput

#if DEBUG
// A receipt changes the first rows. An unrelated animation changes the bottom.
@MainActor private func image(_ capture: Capture, receipt: Bool = false, animation: Bool = false) throws -> CVPixelBuffer {
    var result: CVPixelBuffer?
    CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&result)
    let frame = try #require(result)
    CVPixelBufferLockBaseAddress(frame,[])
    defer { CVPixelBufferUnlockBaseAddress(frame,[]) }
    let base = try #require(CVPixelBufferGetBaseAddress(frame))
    let stride = CVPixelBufferGetBytesPerRow(frame)
    memset(base,0,stride * capture.height)
    if receipt { memset(base,255,stride * 32) }
    if animation { memset(base + stride * (capture.height - 32),255,stride * 32) }
    return frame
}

@MainActor @Test(arguments:["still","immediate","animation","delayed"])
func ordinaryCaptureTiming(scene: String) async throws {
    let capture = Capture()
    let before = try image(capture)
    let after = try image(capture,receipt:scene == "immediate",animation:scene == "animation")
    capture.receive(before,time:1)
    var reads = 0
    capture.snapshot = {
        reads += 1
        return (after,mach_absolute_time())
    }
    let start = ContinuousClock.now
    let quiet = try await capture.afterAction(region:nil)
    let elapsed = ContinuousClock.now - start
    let frame = try capture.fingerprint()
    #expect(reads == 1)
    #expect(frame == Capture.sample(after))
    #expect(quiet == (scene == "still" || scene == "delayed"))
    #expect((capture.shown(frame) != nil) == quiet)
    // Even a static page previously required three 100 ms sleeps.
    #expect(elapsed < .milliseconds(300))
    if scene == "delayed" {
        #expect(frame == Capture.sample(before))
        capture.receive(try image(capture,receipt:true),time:mach_absolute_time())
        #expect(Capture.differs(frame,try capture.fingerprint()))
    }
}

@MainActor @Test(arguments:["missing","stale","streamWins","cancelBefore","cancelDuring","masked","laterMotion"])
func ordinaryCaptureFreshness(route: String) async throws {
    let capture = Capture()
    let before = try image(capture)
    let after = try image(capture,animation:true)
    capture.receive(before,time:1)
    capture.settled = Capture.sample(before)
    let region = route == "masked" ? CGRect(x:0,y:0,width:capture.width,height:100) : nil
    var reads = 0
    capture.snapshot = { [unowned capture] in
        reads += 1
        if route == "cancelDuring" { withUnsafeCurrentTask { $0?.cancel() } }
        if route == "streamWins" {
            capture.receive(after,time:mach_absolute_time())
            return (before,1)
        }
        if route == "missing" { return (after,nil) }
        if route == "stale" { return (after,1) }
        return (route == "laterMotion" ? before : after,mach_absolute_time())
    }
    let work = Task { @MainActor in
        if route == "cancelBefore" { withUnsafeCurrentTask { $0?.cancel() } }
        return try await capture.afterAction(region:region)
    }
    switch route {
    case "cancelBefore","cancelDuring":
        await #expect(throws:CancellationError.self) { try await work.value }
    case "missing","stale":
        await #expect(throws:SessionIssue.staleTimestamp) { try await work.value }
    case "streamWins":
        #expect(try await work.value == false)
        #expect(try capture.fingerprint() == Capture.sample(after))
    case "masked":
        #expect(try await work.value)
        #expect(try capture.shown(capture.fingerprint(region:region)) != nil)
    default:
        #expect(try await work.value)
        capture.receive(after,time:mach_absolute_time())
        #expect(try capture.shown(capture.fingerprint()) == nil)
    }
    #expect(reads == (route == "cancelBefore" ? 0 : 1))
    #expect(capture.settled == nil)
}

@MainActor private final class RenderClock: SessionClock {
    var now = ContinuousClock.now
    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        now = deadline
    }
}

@MainActor private final class PageReceiver: EventPoster {
    var control = "Open"
    var receipts = [String]()
    var onMove: (() -> Void)?
    func post(_ event: OSEvent) {
        if event.kind == .mouseMove { onMove?() }
        if event.kind == .mouseDown { receipts.append(control) }
    }
}

// One ordinary step, one fresh capture, then one independently reviewed
// activation. Count effects at the receiver even when the image lags.
@MainActor @Test(arguments:["ready","animation","delayed","changed","cancelled"])
func ordinaryCaptureReceiver(scene: String) async throws {
    let capture = Capture(), page = PageReceiver(), clock = RenderClock()
    let display = DisplayGeometry(id:1,x:0,y:0,widthPt:100,heightPt:100,scale:1)
    let mapping = Mapping(shotW:100,shotH:100,display:display)
    let input = Executor(testSink:page)
    let bridge = ToolBridge(executor:input,layout:{ [display] },front:{1},appName:{"Surface"},
        targetAt:{ _ in ClickTarget(app:"Surface",window:"Items",role:"AXButton",label:page.control,windowID:2) })
    let blank = try image(capture)
    let ready = try image(capture,receipt:true)
    let animated = try image(capture,receipt:true,animation:true)
    capture.receive(blank,time:1)
    bridge.record(id:"first",mapping:mapping)
    let click = Command.click(x:30,y:10,button:.left,count:1)
    let open = Act(frameID:"first",commands:[click])
    #expect(await bridge.run(open).results == [.ok])
    #expect(page.receipts == ["Open"])
    let delayed = scene == "delayed"
    capture.snapshot = {
        (delayed ? blank : scene == "animation" ? animated : ready,mach_absolute_time())
    }
    let unchanged = try await capture.afterAction(region:nil)
    let pixels = try capture.fingerprint()
    #expect(unchanged == delayed)
    if delayed {
        // A normal fresh frame may precede the render. A requested watch
        // must still wait for the visible change without replaying Open.
        let prior = try #require(capture.shown(pixels))
        let start = clock.now
        let seen = try await capture.watch(1500,region:nil,prior:prior,since:start,clock:clock,proceed:{
            if clock.now - start >= .milliseconds(360) { capture.receive(ready,time:mach_absolute_time()) }
            return true
        })
        #expect(seen == ScreenChange(.changed,changeMs:360,totalMs:900,prior:true))
    }
    #expect(try capture.fingerprint().first == Capture.sample(ready).first)
    #expect(page.receipts == ["Open"])
    page.control = "Send"
    bridge.record(id:"second",mapping:mapping)
    let submit = try JSONDecoder().decode(Act.self,from:Data(
        #"{"frame_id":"second","effect":"external","commands":[{"do":"click","x":30,"y":10}]}"#.utf8))
    #expect(await bridge.run(submit).results == [.confirm])
    #expect(await bridge.approve(submit) { _ in true })
    page.onMove = { [unowned page, unowned input] in
        if scene == "changed" { page.control = "Different" }
        if scene == "cancelled" { input.cancelBatch() }
    }
    let result = await bridge.run(submit,confirmed:true)
    // Another control under the pointer gets the approved press. A cancellation stops it.
    let allowed = scene != "cancelled"
    #expect(result.results == [allowed ? .ok : .interrupted])
    #expect(await bridge.run(submit,confirmed:true).results == [.stale])
    #expect(page.receipts == (allowed ? ["Open",scene == "changed" ? "Different" : "Send"] : ["Open"]))
}

// Nothing about the picture, the control under the pointer or a newer picture stops the click.
@MainActor @Test(arguments:["still","repaint","sameLabel","animation","hover","moved","renewed","prefix","reused","missing","replacement","superseded"])
func suppliedFrameBindsClick(route:String) async throws {
    let page = PageReceiver(), capture = Capture()
    let input = Executor(testSink:page)
    let display = DisplayGeometry(id:1,x:100,y:20,widthPt:512,heightPt:320,scale:2)
    let mapping = Mapping(shotW:capture.width,shotH:capture.height,display:display)
    let bridge = ToolBridge(executor:input,layout:{ [display] },front:{1},appName:{"Surface"},
        targetAt:{ _ in ClickTarget(app:"Surface",window:"Items",role:"AXButton",label:page.control,windowID:2) },
        sendLike:{ _ in false })
    let before = try image(capture)
    let changed = ["repaint","sameLabel","renewed","prefix"].contains(route)
    let later = try image(capture,receipt:changed,animation:route == "animation")
    capture.receive(before,time:1)
    func show(_ id:String) {
        let frame = FrameRecord(id:id,mapping:mapping,layout:[display])
        bridge.record(frame)
    }
    show("old")
    if route == "replacement" { page.onMove = { [unowned page] in page.control = "9" } }
    if route == "superseded" { page.onMove = { [unowned bridge] in bridge.record(id:"later",mapping:mapping) } }
    if route == "hover" { page.onMove = { [unowned page] in page.control = "Other" } }
    if changed && route != "sameLabel" { page.control = "Other" }
    if route == "reused" {
        CVPixelBufferLockBaseAddress(before,[])
        let base = try #require(CVPixelBufferGetBaseAddress(before))
        // The last pixel of the selected control can change independently.
        base.storeBytes(of:UInt32.max,toByteOffset:31 * CVPixelBufferGetBytesPerRow(before) + 159 * 4,as:UInt32.self)
        CVPixelBufferUnlockBaseAddress(before,[])
        capture.receive(before,time:2)
    } else { capture.receive(later,time:2) }
    if route == "renewed" { show("new") }
    let click = Command.click(x:30,y:10,button:.left,count:1)
    let steps:[Command?] = route == "prefix" ? [.key(["tab"]),click] : [click]
    let act = Act(frameID:route == "renewed" ? "new" : "old",commands:steps)
    let result = await bridge.run(act)
    #expect(result.results == Array(repeating:.ok,count:steps.count))
    #expect(page.receipts == [page.control])
    #expect(input.activations == steps.count)
}

@MainActor @Test(arguments:["before","after","unchanged","elsewhere","outsideMask","opaque","replaced"])
func suppliedFrameReview(route:String) async throws {
    let page = PageReceiver(), capture = Capture()
    let display = DisplayGeometry(id:2,x:0,y:0,widthPt:1024,heightPt:640,scale:1)
    let input = Executor(testSink:page)
    var label = route == "opaque" ? "" : "↗"
    let bridge = ToolBridge(executor:input,layout:{ [display] },front:{2},appName:{"Surface"},
        targetAt:{ _ in ClickTarget(app:"Surface",window:"Items",role:"AXButton",label:label,windowID:3) })
    let original = try image(capture)
    let update = try image(capture,receipt:route == "before" || route == "after" || route == "opaque",
                           animation:route == "elsewhere")
    let mask = route == "outsideMask" ? CGRect(x:0,y:0,width:60,height:15) : nil
    capture.receive(original,time:1)
    let mapping = Mapping(shotW:1024,shotH:640,display:display)
    let frame = FrameRecord(id:"shown",mapping:mapping,layout:[display])
    _ = try capture.buffer(region:mask)
    bridge.record(frame)
    if route != "after" { capture.receive(update,time:2) }
    let act = Act(frameID:"shown",commands:[.click(x:25,y:10,button:.left,count:1)])
    var cards = 0
    let decision = await bridge.review(act,inspectMessage:true) { _,_ in
        cards += 1
        return true
    }
    #expect(cards == 1 && decision == .approved)
    if route == "after" { capture.receive(update,time:2) }
    if route == "replaced" { label = "9" }
    let result = await bridge.run(act,confirmed:true)
    #expect(result.results == [.ok] && result.click?.label == label)
    #expect(input.activations == 1)
}
#endif
