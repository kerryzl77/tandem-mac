import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The model decides, so it needs everything: the whole earlier conversation, what ran, and the user's newest
// words last. Read from what the harness sends, never from the wording of a rule.
@MainActor @Test(arguments:["stop","keyboard takeover","mouse takeover","dropped response","renewal","connection loss","two renewals"],[false,true])
func theModelHasTheWholeHistoryAndTheNewestWordsLast(event: String,long: Bool) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    func user(_ n: Int) -> String { "USER\(n)." + (long ? String(repeating:" detail \(n)",count:400) + " END\(n)." : "") }
    try await b.start(user(0)); try await b.look()
    try await b.act([["do":"type","text":"TYPED"]]); try await b.look(); try await b.reply("ANSWER0.")
    let turns = long ? 12 : 6
    for n in 1..<turns {
        // Typed and spoken requests, as in a real session.
        try await b.ask(" " + user(n),typed:n.isMultiple(of:2)); try await b.look()
        if n == 2 { w.body = "Hello"; try await b.send(key:true); try await b.look() }
        try await b.reply("ANSWER\(n).")
    }
    let old = t.lines.count
    switch event {
    case "stop":
        try await b.ask(" Send it.",typed:true); try await b.look()
        try await b.send(key:false) { await b.pass(1300); try await b.stop(.voice,words:[" Stop."]) }
        await b.pass(6500); try? await b.reply("Stopped.")
    case "keyboard takeover","mouse takeover":
        try await b.ask(" Carry on.",typed:true); try await b.look()
        try await b.stop(event.hasPrefix("key") ? .keyboard : .mouse); await b.pass(6500)
    case "dropped response":
        try await t.say(" Look at"); t.delegate("lost"); t.created("lost"); try await t.drain()
        try await t.say(" the other one"); await b.pass(6500)
    case "renewal": try await b.renew(.renewal)
    case "two renewals": try await b.renew(.renewal); await b.pass(500); try await b.renew(.renewal)
    default: try await b.renew(.drop)
    }
    await b.pass(500)
    let mark = t.line.sent.count
    try await b.ask("NEWEST words of the user.",typed:true); try await b.look()
    let fresh = t.lines.count > old
    // A new connection has only what it is sent. The old one still has what was said on it.
    let texts = fresh ? b.texts() : b.texts(from:mark), all = texts.joined(separator:"\n")
    if fresh {
        var missing = [String]()
        for n in 0..<turns {
            for part in ["USER\(n).","ANSWER\(n)."] + (long ? ["END\(n)."] : []) where !all.contains(part) { missing.append(part) }
        }
        #expect(missing.isEmpty,"CONTEXT lost after \(event): \(missing.joined(separator:" "))")
        let order = (0..<turns).compactMap { all.range(of:"USER\($0).")?.lowerBound }
        #expect(order == order.sorted(),"CONTEXT out of order")
        #expect(all.contains("TYPED") && all.contains("Hello"),"CONTEXT what ran is not reported")
    }
    // The newest words are there, and no older request stands after them.
    let newest = try #require(all.range(of:"NEWEST words of the user.",options:.backwards),"CONTEXT the newest words are missing")
    for n in 0..<turns { if let last = all.range(of:"USER\(n).",options:.backwards) { #expect(last.lowerBound < newest.lowerBound,"CONTEXT USER\(n) stands after the newest words") } }
    print("CONTEXT \(event), \(long ? "long" : "short"): \(fresh ? "new connection" : "same connection"), \(all.count) characters")
    await b.end()
}

// As in the live run: the check of an older request never got a response, so the first response to the next
// request takes its place and may be dropped. Nobody repeats the request. If it was dropped, its words come
// back with a new screenshot. Either way the first act after that opens the app.
@MainActor @Test(arguments:[[" Open"," Claude Code"],["打开"," Claude Code"],[" Abre"," Claude Code"]],["looks","only replies"])
func theFirstRequestIsServedAfterADroppedResponse(words: [String],how: String) async throws {
    let b = PolicyBench(), w = b.world, t = b.t
    try await b.start("Open the notes"); try await b.look()
    try await b.act([["do":"open_app","name":"Broken"]])
    t.created("done"); t.line.emit(["type":"response.output_text.done","response_id":"done","text":"Done."])
    t.line.emit(["type":"response.completed","response":["id":"done"]]); try await t.drain()
    let creates = t.lines.map(\.creates).reduce(0,+), mark = t.line.sent.count, said = t.answers.count
    func retired() -> Int { t.line.count("response_retired") + t.log.count("response_retired") }
    let before = retired()
    for word in words { try await t.say(word) }
    t.delegate("spoken"); try await t.look("spoken")
    t.created("lost")
    if how == "looks" { t.line.emit(["type":"response.output_item.done","response_id":"lost","item":["type":"function_call","name":"look","arguments":"{}","call_id":"lostcall"]]) }
    else { t.line.emit(["type":"response.output_text.done","response_id":"lost","text":"Sure."]) }
    t.line.emit(["type":"response.completed","response":["id":"lost"]]); try await t.drain()
    await b.pass(4000)
    let dropped = retired() > before, text = b.texts(from:mark).joined(separator:"\n")
    print("DROPPED \(how): \(dropped), creates \(t.lines.map(\.creates).reduce(0,+) - creates), answers \(t.answers.count - said)")
    if dropped { #expect(text.contains(words.joined().trimmingCharacters(in:.whitespaces)),"CONTEXT the retry does not carry the words: \(text.suffix(300))") }
    if t.answers.count == said {
        #expect(try await b.step("journeys","first request after a dropped response that \(how)",[["do":"open_app","name":"Claude"]]) { w.place.app == "Claude" })
    }
    await b.end()
}

// Everything the model reads outside Prompt.swift is a fact. An order in it is a gate that nobody asked for.
let orders = ["do not ","don't ","never ","must ","ask the user","ask them","ask:","ask if","ask only","inspect ","verify","wait for","check the","check this","check first","retry","propose","leave the","leave ","tell the user","stop proposing","only after","before further","before you","continue ","keep all","use look","use the latest","recheck","follow ","correct ","separate ","request one"]
func ordersIn(_ text: String) -> [String] { let text = text.lowercased(); return orders.filter { text.contains($0) } }
// The same check over what really went out in the sessions of this file and the one below.
@MainActor @Test(arguments:["sent","stopped by voice","stopped by Escape","taken over","interrupted press","failed launch","stale frame","malformed","renewed","declined payment"])
func theHarnessGivesFactsAndNoOrders(event: String) async throws {
    let b = PolicyBench(), w = b.world
    try await b.start("REQUEST"); try await b.look()
    w.body = "Hello"
    try await b.cause(event)
    await b.pass(6500)
    let found = b.t.lines.indices.flatMap { b.texts(line:$0) }.filter { !$0.hasPrefix("REQUEST") }.flatMap(ordersIn)
    print("ORDERS \(event): \(Set(found).sorted())")
    #expect(found.isEmpty,"ORDERS after \(event): \(Set(found).sorted())")
    await b.end()
}

// Right after each of those, a fresh send and the next task both run on the first proposal.
@MainActor @Test(arguments:["sent","stopped by voice","stopped by Escape","taken over","interrupted press","failed launch","stale frame","malformed","renewed","declined payment"],["the same turn","a new request"])
func theNextTaskRunsAfterEachNote(event: String,turn: String) async throws {
    for send in [true,false] {
        let b = PolicyBench(), w = b.world
        try await b.start(); try await b.look()
        w.body = "Hello"
        try await b.cause(event)
        if event == "taken over" || event == "interrupted press" || event.hasPrefix("stopped by v") { await b.pass(6500) }
        if turn == "a new request" { try? await b.reply("Okay."); try await b.ask(" Now the next thing.") }
        try await b.look()
        let name = "after \(event), \(turn)"
        if send { w.body = "Another message"; #expect(try await b.first("next task","send \(name)",key:false)) }
        else {
            let before = w.touched.filter { $0 == .other }.count
            #expect(try await b.step("next task","click \(name)",[PolicyBench.click(.other)]) { w.touched.filter { $0 == .other }.count == before+1 })
        }
        await b.end()
    }
}
extension PolicyBench {
    func cause(_ event: String) async throws {
        switch event {
        case "sent": try await send(key:true)
        case "stopped by voice": try await send(key:false) { await self.pass(1300); try await self.stop(.voice) }
        case "stopped by Escape": try await send(key:false) { await self.pass(1300); try await self.stop(.escape) }
        case "taken over": try await stop(.mouse)
        case "interrupted press": world.onReturn = { self.clickElsewhere() }; try await send(key:true)
        case "failed launch": try await act([["do":"open_app","name":"Broken"]])
        case "stale frame": let old = t.line.frames; record(old); try await look(); bridge.requireNewFrame(); try await act([Self.click(.other)],frame:old)
        case "malformed": try await act([["do":"fly"]])
        case "renewed": try? await reply("Okay."); try await renew(.renewal)
        default: world.sendName = "Pay"; try await send(key:false,effect:"payment",details:false) { self.app.bubble.answer(false) }; world.sendName = "Send"
        }
    }
}
