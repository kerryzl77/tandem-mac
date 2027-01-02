import CoreGraphics
import Foundation
import Testing
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Owner decision, December 31: the model gets the whole session, uncut and in order, with the newest
// instruction last. Everything here reads what the new connection was really sent. The service, the
// screen and the model's calls are scripted. The loop, brain, renewal and record are the product's.

extension Talk {
    // Everything a connection was sent as text, in order.
    fileprivate func told(_ line: Line) -> [String] {
        line.sent.compactMap { $0["item"] as? Object }.flatMap { (($0["content"] ?? $0["output"]) as? [Object]) ?? [] }
            .compactMap { $0["text"] as? String }
    }
    fileprivate func act(_ id: String, _ commands: [Object], effect: String = "none", send: Object? = nil) async throws {
        var packet: Object = ["frame_id":"f_\(line.frames)","commands":commands,"effect":effect]
        packet["send"] = send
        try await plain(id,arguments:String(decoding:JSONSerialization.data(withJSONObject:packet),as:UTF8.self))
    }
    // Runs through the loop's own record, as Loop.attempt does.
    fileprivate func records(_ result: @escaping (Act) -> BatchResult) {
        dispatch = { [unowned self] act,approved in
            if let held = loop.guardEffect(act,approved:approved) { return held }
            let result = result(act)
            loop.effectFinished(result)
            return result
        }
    }
    // The service replaces the connection at its planned time, or it drops.
    fileprivate func replace(planned: Bool, owed: Bool = false) async throws {
        guard planned else { return try await drop(owed:owed) }
        loop.policy.connected(expiresAt:clock.now + .seconds(300))
        let count = lines.count
        loop.considerRenewal()
        try await until("next connection") { lines.count == count + 1 }
        line.emit(["type":"session.started"])
        try await until("first frame") { line.frames == 1 && (owed || brain.idle) }
    }
}

private func ok(_ act: Act) -> BatchResult {
    var result = BatchResult(Array(repeating:.ok,count:act.commands.count))
    result.posted_characters = act.commands.reduce(0) { if case .type(let text)? = $1 { $0 + text.count } else { $0 } }
    return result
}

@MainActor @Test(arguments:[true,false]) func theWholeSessionReachesTheNextConnection(planned: Bool) async throws {
    let t = Talk()
    try await t.start()
    t.records(ok)
    let rounds = 110
    var expected = [String]()
    for i in 1...rounds {
        let request = "Request \(i): " + String(repeating:"detail \(i) ",count:12) + "END\(i)"
        let typed = "Text \(i) starts here " + String(repeating:"word \(i) ",count:i == 50 ? 900 : 5) + "and ends \(i)."
        try await t.loop.submit(request)
        try await t.act("type\(i)",[["do":"type","text":typed]])
        try await t.answer("Reply \(i): the text is in the document.")
        expected += [request,typed,"Reply \(i): the text is in the document."]
        // The service holds 128 items for each connection, so a session this long spans several.
        if i.isMultiple(of:20) { try await t.replace(planned:true) }
    }
    try #require(expected.count > 300 && expected.joined().count > 24_000)
    // The newest request is still in progress. A stopped send belongs to it.
    let newest = "Send the summary to Robin, then stop."
    try await t.loop.submit(newest)
    try await t.act("send",[["do":"key","chord":"return"]],effect:"external",
                    send:["kind":"message","authority":"ordinary","recipient":"Robin","body":"Summary for Robin, whole and exact"])
    try await t.answer("I did not send it.")
    try await t.replace(planned:planned)

    let told = t.told(t.line).filter { !$0.hasPrefix("{") }, all = told.joined(separator:"\n")
    var from = all.startIndex
    for text in expected {
        guard let found = all.range(of:text,range:from..<all.endIndex) else { Issue.record("Missing or out of order: \(text.prefix(60))"); break }
        from = found.upperBound
    }
    // Each once.
    for text in expected + [newest] { #expect(all.components(separatedBy:text).count == 2,"\(text.prefix(60))") }
    #expect(told.last == "Latest request from the user: " + newest)
    // The result of an action, and the stopped send with its text, its receiver and what became of it.
    #expect(all.contains("succeeded") && all.contains("Reply 110"))
    let stopped = told.first { $0.contains("Summary for Robin, whole and exact") }
    #expect(stopped?.contains("Robin") == true && stopped?.contains("skipped") == true && stopped?.contains("did not run") == true)
    // It is context. Nothing asks the model for a turn, and nothing ran.
    #expect(t.line.creates == 0 && t.line.executed.isEmpty)
    let seedItems = t.line.sent.filter { event in
        (((event["item"] as? Object)?["content"] as? [Object])?.first?["text"] as? String)?.hasPrefix("{") == false
    }
    #expect(seedItems.count == 1)
    print("CONTEXT planned=\(planned) entries=\(told.count) bytes=\(all.utf8.count) messages=\(seedItems.count)")
    await t.finish()
}

// Words spoken just before the loss, or never handed over, are told once and answered once.
@MainActor @Test(arguments:[true,false]) func wordsAroundAReplacementAreToldOnce(planned: Bool) async throws {
    let t = Talk()
    try await t.start()
    try await t.loop.submit("Write OAK")
    try await t.answer("OAK is written.")
    let words = "Now write PINE under it"
    try await t.say(words)
    // A planned replacement waits for the words to be handled.
    try await t.replace(planned:false,owed:true)
    for _ in 0..<8 { t.clock.advance(.seconds(1)); try await t.drain() }
    let told = t.told(t.line).filter { !$0.hasPrefix("{") }, all = told.joined(separator:"\n")
    #expect(all.components(separatedBy:words).count == 2 && all.components(separatedBy:"OAK is written.").count == 2)
    #expect(told.contains("Latest request from the user: " + words) && t.line.creates == 1)
    if planned {
        try await t.answer("PINE is written.")
        try await t.answer("PINE is written.")      // To the one reminder after the loss.
        try await t.replace(planned:true)
        let again = t.told(t.line).joined(separator:"\n")
        #expect(again.components(separatedBy:words).count == 2 && again.contains("PINE is written."))
    }
    await t.finish()
}

@MainActor @Test func aPasswordIsNeverInTheContext() async throws {
    let t = Talk()
    try await t.start()
    t.records { act in
        if case .type(let text)? = act.commands.first, text == "hunter2-correct-horse" {
            return BatchResult([.failed],note:InputFailure.protectedField.description)
        }
        return ok(act)
    }
    try await t.loop.submit("Open the account page")
    try await t.act("a",[["do":"type","text":"hunter2-correct-horse"]])
    try await t.act("b",[["do":"type","text":"plain words"]])
    try await t.answer("The page needs your password.")
    try await t.drop()
    let all = t.told(t.line).joined(separator:"\n")
    #expect(!all.contains("hunter2") && all.contains("password field"))
    #expect(all.contains("plain words"))
    await t.finish()
}

// A stop and a takeover are facts in their place in the order.
@MainActor @Test func stopsAndTakeoversAreInTheOrder() async throws {
    let t = Talk()
    try await t.start()
    t.records(ok)
    try await t.loop.submit("Write OAK")
    try await t.act("a",[["do":"type","text":"OAK"]])
    t.loop.stopTask(control:.button)
    try await t.loop.submit("Write PINE")
    try await t.act("b",[["do":"type","text":"PINE"]])
    try t.brain.pause()
    t.brain.resume()
    try await t.drain()
    try await t.drop()
    let all = t.told(t.line).filter { !$0.hasPrefix("{") }
    func at(_ text: String) -> Int { all.firstIndex { $0.contains(text) } ?? -1 }
    #expect(0 < at("Write OAK") && at("Write OAK") < at("“OAK”") + at("\"OAK\"") + 1)
    #expect(at("pressed Stop") > at("Write OAK") && at("used the mouse or keyboard") > at("pressed Stop"))
    // The request has no answer, so Tandem's one question follows it.
    #expect(all.dropLast().last == "Latest request from the user: Write PINE")
    #expect(all.last?.hasPrefix("The service connection was replaced while this request was in progress.") == true && t.line.creates == 1)
    await t.finish()
}

// The card the user saw is a fact too: its text, how it closed, and that nothing ran.
@MainActor @Test func aStoppedCardIsToldWithItsText() async throws {
    let w = Withdrawal(), t = w.t
    try await w.start(source:"escape")
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.isEmpty)
    try await w.turn("later","No, not yet")
    try await t.drop()
    let told = t.told(t.line).filter { !$0.hasPrefix("{") }
    let card = try #require(told.firstIndex { $0.contains("A card was shown to the user: " + w.cards[0]) })
    #expect(told[card + 1] == "Tandem's record: a card was shown and the user pressed Escape. The action did not run. 0 inputs were posted.")
    // The request has no answer, so Tandem's one question follows it.
    #expect(told.dropLast().last == "Latest request from the user: No, not yet")
    #expect(told.last?.hasPrefix("The service connection was replaced while this request was in progress.") == true && t.line.creates == 1)
    t.loop.stop()
}

// MARK: Size

@Test func aLongContextIsSplitOverMessagesWithoutACut() {
    let big = String(repeating:"漢字 \"quoted\" \\ line\n",count:20_000), parts = ["This is a rebuilt conversation. Head","small",big,"last"]
    let messages = Conversation.messages(parts)
    #expect(messages.count > 1)
    for message in messages {
        let content = message.map { ["type":"input_text","text":$0] }
        let event: Object = ["type":"response.item.create","event_id":UUID().uuidString,
                             "item":["type":"message","role":"user","content":content] as Object]
        // The data channel took 245,760 bytes and refused 326,040.
        #expect(try! JSONSerialization.data(withJSONObject:event,options:[.withoutEscapingSlashes]).count < 245_760)
        #expect(message[0].hasPrefix(Conversation.mark))
    }
    #expect(messages.flatMap { $0 }.filter { $0 != Conversation.mark + " Continued." }.joined() == parts.joined())
}

@Test func aFullContextLeavesRoomToWork() {
    let lines = (0..<9_000).map { Conversation.Line("\($0) " + String(repeating:"x",count:400),request:$0 % 3 == 0) }
    let start = ContinuousClock.now
    let seed = Seed.build(SeedInput(openTasks:"",conversation:lines))
    let messages = Conversation.messages(seed)
    print("CONTEXT full bytes=\(seed.joined().utf8.count) messages=\(messages.count) build=\(ContinuousClock.now - start)")
    #expect(seed.joined().utf8.count > 1_900_000)
    #expect(seed[1].contains("oldest") && seed[1].contains("left out") && seed.last!.hasPrefix("Latest request from the user: 8997 "))
    #expect(seed.contains { $0.hasPrefix("8999 ") })
    // The service allows 128 items and 4,194,304 bytes for each connection.
    var history = BackendHistory()
    for message in messages {
        history.record(["type":"response.item.create","item":["type":"message","role":"user",
                        "content":message.map { ["type":"input_text","text":$0] }] as Object])
    }
    #expect(!history.due && history.items < 16)
}

// The log on disk gets the size of a rebuilt conversation, never its words.
@MainActor @Test func theLogKeepsOnlyTheSizeOfTheContext() throws {
    let event: Object = ["type":"response.item.create","item":["type":"message","role":"user",
        "content":[["type":"input_text","text":Seed.header],["type":"input_text","text":"Private words"]]] as Object]
    let clean = String(describing:EventLog.scrub(event))
    #expect(!clean.contains("Private words") && clean.contains("bytes"))
}
