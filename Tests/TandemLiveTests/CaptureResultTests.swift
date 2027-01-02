import CoreVideo
import Foundation
import Testing
@testable import TandemCapture
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

#if DEBUG
// What ran is reported once, whatever the picture after it does. The product's capture, bridge, loop and
// brain over a scripted service, with a screen whose pictures and times the test sets.
@MainActor final class PictureDesk: EventPoster {
    static let main = DisplayGeometry(id:1,x:0,y:0,widthPt:1024,heightPt:640,scale:1)
    private(set) var t: Talk!, bridge: ToolBridge!
    var presses = 0, cards = 0, shade: UInt8 = 0, calls = 0
    var layout = [PictureDesk.main], started = false
    var onPress: (() -> Void)?, onCard: (() -> Void)?
    var capture: Capture { t.loop.capture }

    func post(_ e:OSEvent) {
        guard e.kind == .mouseDown else { return }
        presses += 1
        let hook = onPress
        onPress = nil
        hook?()
    }
    func image() -> CVPixelBuffer {
        shade &+= 40
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil,capture.width,capture.height,kCVPixelFormatType_32BGRA,nil,&made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer,[])
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        memset(CVPixelBufferGetBaseAddress(buffer)!,Int32(shade),CVPixelBufferGetBytesPerRow(buffer) * capture.height)
        return buffer
    }
    func stream() { capture.receive(image(),time:mach_absolute_time()) }

    func start() async throws {
        t = Talk(poster:self)
        t.loop.describeConfirmation = true
        capture.displays = { [unowned self] in layout }
        capture.begin(layout)
        capture.permitted = { true }
        capture.snapshot = { [unowned self] in (image(),mach_absolute_time()) }
        stream()
        bridge = ToolBridge(executor:t.reviewExecutor,layout:{ [unowned self] in layout },front:{1},appName:{"Board"},
            targetAt:{_ in ClickTarget(app:"Board",window:"Items",role:"AXButton",label:"Next",windowID:5)},
            messageField:{_ in false},focus:{("AXGroup","","Items")},draft:{nil})
        t.bridge = bridge
        t.shoot = { [unowned self] in try t.loop.picture(bridge) }
        // The opening frame is not under test. Settling takes real time and the opening counts turns.
        t.settle = { [unowned self] in started ? try await t.loop.settled(ordinary:false) : true }
        t.wired = { [unowned self] in t.loop.attachCapture($0) }
        t.decide = t.loop.reviewHandler(bridge:bridge,denyRisky:false) { [unowned self] _ in
            cards += 1
            onCard?()
            onCard = nil
            t.clock.advance(.seconds(5))
            t.loop.reviewSource = "countdown"
            return true
        }
        t.dispatch = { [unowned self] act,approved in await t.loop.run(act,approved:approved,bridge:bridge) }
        try await t.start()
        started = true
        t.line.legacyActions = false
        try await t.loop.submit("Go through the items")
    }
    // The settling of a picture takes real time.
    func until(_ what:String,_ done:() -> Bool) async throws {
        for _ in 0..<2000 { if done() { return }; try await Task.sleep(for:.milliseconds(5)) }
        throw Failure("Never happened: " + what)
    }
    func outputs(_ call:String) -> [Object] {
        t.line.sent.compactMap { $0["item"] as? Object }.filter { $0["call_id"] as? String == call }
    }
    // One call. Its payload, or nil if the session ended instead.
    func call(_ name:String,_ arguments:Object = [:]) async throws -> Object? {
        calls += 1
        let id = "call\(calls)"
        t.created(id)
        t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":name,"call_id":id,
            "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)]])
        t.line.emit(["type":"response.completed","response":["id":id]])
        try await until("result of \(id)") { !outputs(id).isEmpty || t.failure != nil }
        for _ in 0..<200 { await Task.yield() }
        #expect(outputs(id).count == (t.failure == nil ? 1 : 0))
        guard let parts = outputs(id).first?["output"] as? [Object], let text = parts.first?["text"] as? String else { return nil }
        var payload = try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
        payload["images"] = parts.count - 1
        return payload
    }
    var newest = ""
    func look() async throws -> Object {
        let seen = try #require(try await call("look"))
        newest = seen["frame_id"] as? String ?? newest
        return seen
    }
    func click(approved:Bool = false, commands:[Object]? = nil) async throws -> Object? {
        let seen = try await call("act",["frame_id":newest,"effect":approved ? "external" : "none",
                                         "commands":commands ?? [["do":"click","x":20,"y":40]]])
        newest = seen?["frame_id"] as? String ?? newest
        return seen
    }
    static func statuses(_ seen:Object?) -> [String] {
        (seen?["results"] as? [Object] ?? []).map { ($0["code"] as? String) ?? $0["status"] as? String ?? "" }
    }
    func finish() async { onPress = nil; await t.finish() }
}

@MainActor @Test(arguments:["ordinary","approved"],["old","missing","noStill","noFrame"])
func aPressIsReportedWhateverThePictureDoes(route:String,fault:String) async throws {
    for place in ["first","second"] { try await pressAndPicture(route,fault,place) }
}
@MainActor private func pressAndPicture(_ route:String,_ fault:String,_ place:String) async throws {
    let desk = PictureDesk(), approved = route == "approved"
    try await desk.start()
    _ = try await desk.look()
    if place == "second" {
        #expect(PictureDesk.statuses(try await desk.click(approved:approved)) == ["succeeded"])
    }
    let before = desk.presses
    desk.onPress = { [unowned desk] in
        if fault == "noFrame" { desk.capture.begin(desk.layout) }
        desk.capture.noStill = fault == "noStill" || fault == "noFrame"
        desk.capture.snapshot = { [unowned desk] in (desk.image(),fault == "old" ? 1 : nil) }
    }
    let seen = try await desk.click(approved:approved)
    #expect(PictureDesk.statuses(seen) == ["succeeded"] && desk.presses == before + 1)
    #expect(desk.t.failure == nil)
    let note = seen?["picture_note"] as? String
    if fault == "noFrame" {
        #expect(seen?["images"] as? Int == 0 && seen?["frame_id"] == nil)
        #expect(note?.hasPrefix("No picture came with this result") == true)
    } else {
        #expect(seen?["images"] as? Int == 1 && seen?["frame_id"] as? String == desk.newest)
        #expect(note == "No change of the screen has arrived since the last input finished.")
    }
    if approved { #expect((seen?["next_step"] as? String)?.contains("ran once") == true) }
    // The stream delivers a later picture. The next look has it, without the note, and the next press runs.
    desk.stream()
    guard desk.t.failure == nil else { return }
    let next = try await desk.look()
    #expect(next["images"] as? Int == 1 && next["picture_note"] == nil && desk.presses == before + 1)
    #expect(PictureDesk.statuses(try await desk.click(approved:approved)) == ["succeeded"] && desk.presses == before + 2)
    await desk.finish()
}

// Opening an app posts no event. A picture from before it says so all the same.
@MainActor @Test(arguments:["open_app","click"],[true,false])
func anOldPictureAfterAnyInputHasItsNote(what:String,old:Bool) async throws {
    let desk = PictureDesk()
    try await desk.start()
    desk.t.reviewExecutor.testLaunch = { _ in nil }
    _ = try await desk.look()
    if old { desk.capture.snapshot = { [unowned desk] in (desk.image(),1) } }
    let seen = try await desk.click(commands:what == "click" ? nil : [["do":"open_app","name":"Notes"]])
    #expect(PictureDesk.statuses(seen) == ["succeeded"] && desk.t.failure == nil)
    #expect((seen?["picture_note"] != nil) == old)
    await desk.finish()
}

// Nothing on the screen changes after an approved press, so the stream sends nothing. A still is there to
// be had: the result and the looks after it carry a new picture and no note.
@MainActor @Test func anUnchangedScreenAfterACardIsNoFault() async throws {
    let desk = PictureDesk()
    try await desk.start()
    _ = try await desk.look()
    let seen = try await desk.click(approved:true)
    #expect(PictureDesk.statuses(seen) == ["succeeded"] && seen?["images"] as? Int == 1 && seen?["picture_note"] == nil)
    for _ in 0..<2 {
        let next = try await desk.look()
        #expect(next["picture_note"] == nil)
    }
    #expect(desk.presses == 1 && desk.t.failure == nil)
    await desk.finish()
}

// Control: with nothing wrong there is no note.
@MainActor @Test(arguments:["ordinary","approved"])
func aLaterPictureCarriesNoNote(route:String) async throws {
    let desk = PictureDesk()
    try await desk.start()
    _ = try await desk.look()
    desk.onPress = { [unowned desk] in Task { @MainActor in try? await Task.sleep(for:.milliseconds(50)); desk.stream() } }
    let seen = try await desk.click(approved:route == "approved")
    #expect(PictureDesk.statuses(seen) == ["succeeded"] && seen?["picture_note"] == nil && seen?["images"] as? Int == 1)
    await desk.finish()
}

// Control: a capture that has ended, or a permission taken away, ends the session. The record still says
// that the press ran.
@MainActor @Test(arguments:["ordinary","approved","permission"])
func anEndedStreamKeepsTheRecordOfThePress(route:String) async throws {
    let desk = PictureDesk()
    try await desk.start()
    _ = try await desk.look()
    desk.onPress = { [unowned desk] in
        guard route == "permission" else { return desk.capture.fail("The stream ended") }
        desk.capture.permitted = { false }
        desk.capture.noStill = true
    }
    #expect(try await desk.click(approved:route == "approved") == nil)
    #expect(desk.t.failure != nil && desk.presses == 1)
    let record = desk.t.loop.conversation.lines().map { "\($0)" }.joined(separator:"\n")
    #expect(record.contains("This Mac recorded: succeeded"))
}
#endif
