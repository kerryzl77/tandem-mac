import Foundation
import Testing
import ClockSupport
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// When does a spoken request end? It never grows without end, a send that ran never comes back as something to do,
// and an old "Stop" or "Do not" never reads as if it belonged to the next request.

@MainActor extension PolicyBench {
    func settle() async { for _ in 0..<300 { await Task.yield() } }
    // One response: Live's own, or the answer to a request of Tandem's.
    func respond(_ id: String,live: Bool,text: String?) async {
        if live { t.delegate(id) }
        t.created(id); await settle()
        if let text { t.line.emit(["type":"response.output_text.done","response_id":id,"text":text]) }
        t.line.emit(["type":"response.completed","response":["id":id]]); await settle()
    }
    // Everything given to the model from a place on, for each request for a response.
    func requests(from line: Int,_ item: Int) -> [String] {
        var found = [String](), text = ""
        for n in line..<t.lines.count {
            for event in t.lines[n].sent.dropFirst(n == line ? item : 0) {
                if event["type"] as? String == "response.create" { found.append(text); text = ""; continue }
                let item = event["item"] as? Object
                for part in (item?["content"] as? [Object] ?? [])+(item?["output"] as? [Object] ?? []) { if let more = part["text"] as? String { text += more+"\n" } }
            }
        }
        return found
    }
}

// Thirty rounds of talk. Every sentence is answered. The next request then holds at most the last rounds.
@MainActor @Test(arguments:["answered in text","answered in silence","answered by voice, then by Tandem's request","the next sentence before the answer ends",
                            "the next sentence before the answer ends, to the last","the next sentence before the answer begins","a takeover after each","a watch check after each","a loss now and then"])
func aSpokenRequestDoesNotGrowForEver(talk: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start(); try await b.look(); try await b.reply("Robin has it.")
    let rounds = 30
    var asked = 0, last: Int?
    func words(_ n: Int) -> String { " Remark \(n) of mine." }
    for n in 1...rounds {
        switch talk {
        case "answered in text": try await t.say(words(n)); await b.respond("r\(n)",live:true,text:"Yes \(n)."); await b.pass(1500)
        case "answered in silence": try await t.say(words(n)); await b.respond("r\(n)",live:true,text:nil); await b.pass(1500)
        case "answered by voice, then by Tandem's request":
            let from = t.line.creates
            try await t.say(words(n)); try await t.voice("I hear you.")
            asked += try await b.served(from,for:6000)
        case "the next sentence before the answer ends","the next sentence before the answer ends, to the last":
            if n == 1 { try await t.say(words(1)) }
            t.delegate("r\(n)"); t.created("r\(n)"); await b.settle()
            t.line.emit(["type":"response.output_text.done","response_id":"r\(n)","text":"Yes \(n)."])
            if n < rounds { try await t.say(words(n+1)) }
            else if talk.hasSuffix("last") { last = t.line.sent.count; try await t.say(" Now open the calendar.") }
            t.line.emit(["type":"response.completed","response":["id":"r\(n)"]]); await b.settle(); if last == nil { await b.pass(500) }
        case "the next sentence before the answer begins":
            if n == 1 { try await t.say(words(1)) }
            t.delegate("r\(n)"); await b.settle()
            if n < rounds { try await t.say(words(n+1)) }
            t.created("r\(n)"); await b.settle()
            t.line.emit(["type":"response.output_text.done","response_id":"r\(n)","text":"Yes \(n)."])
            t.line.emit(["type":"response.completed","response":["id":"r\(n)"]]); await b.settle(); await b.pass(500)
        case "a takeover after each":
            try await t.say(words(n)); await b.respond("r\(n)",live:true,text:"Yes \(n).")
            let from = t.line.creates; try await b.stop(.mouse); asked += try await b.served(from,for:6500)
        case "a watch check after each":
            try await t.say(words(n)); await b.respond("r\(n)",live:true,text:"Yes \(n)."); await b.pass(5000)
            if try await t.brain.wake("A check is due.") { await b.respond("w\(n)",live:false,text:"Nothing new.") }
        default:
            try await t.say(words(n)); await b.respond("r\(n)",live:true,text:"Yes \(n).")
            if n % 10 == 0 { await b.pass(90_000); let count = t.lines.count; t.line.close(); try await b.reconnected(count); let from = 0; asked += try await b.served(from,for:6000) }
        }
    }
    if last == nil { try await b.served(t.line.creates,for:6000) }
    let line = t.lines.count-1, item = last ?? t.line.sent.count
    if last == nil { try await t.say(" Now open the calendar.") }
    let from = t.line.creates; try await b.served(from,for:9000)
    let given = b.requests(from:line,item)
    let old = (1...rounds).filter { n in given.contains { $0.contains(words(n).trimmingCharacters(in:.whitespaces)) } }
    print("GROWS \(talk) | \(asked) asked in between | \(given.count) requests at the end, \(given.map(\.utf8.count)) bytes, old remarks in them \(old)")
    #expect(given.count == 1,"\(talk): \(given.count) requests")
    #expect(old.allSatisfy { $0 >= rounds-2 },"\(talk): \(old.count) answered remarks came back: \(given.last?.suffix(700) ?? "")")
    await b.end()
}

// Whether a text gives "Send it." as something to do. Beside it stands neither what ran nor that it is over. A takeover
// note's "previous_request" is past by its name.
@MainActor private func askedAgain(_ text: String) -> Bool {
    text.split(separator:"\n{").contains { part in
        // A message of Tandem's own ends the picture's facts before it.
        let plain = part.split(separator:"\n").filter { !$0.hasPrefix("{") && !$0.hasSuffix("}") }.joined(separator:"\n")
            .replacingOccurrences(of:"\"Send it.\"",with:"")          // Only quoted as what was said before.
        let note = part.split(separator:"\n").first { $0.contains("\"takeover\"") }.map(String.init) ?? ""
        let current = note.range(of:#""current_request":" ?Send it"#,options:.regularExpression) != nil
        return plain.contains("Send it") && !OutcomeText.told(plain) && !OutcomeText.closed(plain) || current && !OutcomeText.told(note) && !OutcomeText.closed(note)
    }
}

// "Send it." has run. Whatever follows, no text gives it to the model again without saying that it ran, and a model
// that does what a text asks opens no second card.
@MainActor @Test(arguments:["words during the card","words before the closing answer","words while the closing answer runs","words after the answer",
                            "words after a silent end","two sentences before the closing answer","a takeover, then words","words, then a takeover",
                            "words, then a loss","a loss, then words","words, then a renewal","a loss and no words","a takeover and no words"],["voice","Tandem"])
func aSendThatRanIsNotAskedForAgain(after: String,route: String) async throws {
    for thanks in [" And thank Sam."," Good."] {
        let b = PolicyBench(), t = b.t, w = b.world
        try await b.start("Look at the message"); try await b.look(); try await b.reply("It is ready.")
        w.body = "Hello"
        // Live makes the response from the words, or Tandem asks for it after the quiet.
        let before = t.line.creates
        try await t.say(" Send it.")
        if route == "voice" { t.delegate("send") } else { for _ in 0..<40 where t.line.creates == before { await b.pass(250) } }
        t.created("send"); await b.settle()
        var line = t.lines.count-1, item = t.line.sent.count
        try await b.send(key:false,response:"send") {
            t.line.emit(["type":"response.completed","response":["id":"send"]]); await b.settle()
            if after == "words during the card" { await b.pass(1000); try await t.say(thanks) }
        }
        #expect(b.posts == 1 && b.cards == 1,"\(after), \(route): the send itself. \(b.why())")
        func close(_ text: String?) async { await b.respond("closing",live:false,text:text) }
        switch after {
        case "words during the card": await close("Sent.")
        case "words before the closing answer": try await t.say(thanks); await close("Sent.")
        case "two sentences before the closing answer": try await t.say(thanks); await b.pass(1000); try await t.say(" Wait, one more."); await close("Sent.")
        case "words while the closing answer runs":
            t.created("closing"); await b.settle(); try await t.say(thanks)
            t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"Sent."]); t.line.emit(["type":"response.completed","response":["id":"closing"]]); await b.settle()
        case "words after the answer": await close("Sent."); await b.pass(2000); try await t.say(thanks)
        case "words after a silent end": await close(nil); await b.pass(2000); try await t.say(thanks)
        case "a takeover, then words": try await b.stop(.mouse); await b.pass(500); try await t.say(thanks)
        case "words, then a takeover": try await t.say(thanks); try await b.stop(.mouse)
        case "a takeover and no words": try await b.stop(.mouse)
        case "words, then a renewal": await close("Sent."); try await t.say(thanks); try? await b.renew(.renewal)
        default:
            if after == "words, then a loss" { try await t.say(thanks) }
            line = t.lines.count; item = 0
            let count = t.lines.count; t.line.close(); try await b.reconnected(count)
            if after == "a loss, then words" { try await t.say(thanks) }
        }
        // The model answers everything it is asked.
        for _ in 0..<3 { try await b.served(t.line.creates,for:250) }
        var seen = t.line.creates, asked = 0
        for _ in 0..<80 {
            await b.pass(250)
            guard t.line.creates > seen else { continue }
            seen = t.line.creates; asked += 1
            // A model that does what the newest text says is still to do.
            if b.requests(from:line,item).last.map(askedAgain) == true {
                w.body = "Hello"; t.created("later\(asked)"); try await b.send(key:false,response:"later\(asked)")
                t.line.emit(["type":"response.completed","response":["id":"later\(asked)"]]); await b.settle()
            } else { await b.respond("later\(asked)",live:false,text:"Okay.") }
        }
        let given = b.requests(from:line,item)
        let again = given.filter(askedAgain)
        if after == "a loss and no words" { #expect(!given.isEmpty,"\(after), \(route): the send ran, and nobody asks the model to tell the user. \(b.why())") }
        print("SENT \(after), \(route),\(thanks) | \(given.count) requests, \(asked) of them later | \(again.count) texts without the outcome")
        #expect(again.isEmpty,"\(after), \(route),\(thanks): \(again.first.map { String($0.replacingOccurrences(of:"\n",with:" / ").suffix(1100)) } ?? "")")
        // A touch that leaves the closing answer unused sends the request again. The text reply to that brings one reminder (4.2.3).
        #expect(asked <= (after.contains("takeover") ? 3 : 2),"\(after), \(route),\(thanks): asked \(asked) times")
        if asked > 1 { print("ASKED \(after), \(route),\(thanks): \(given.map { String($0.replacingOccurrences(of:"\n",with:" / ").suffix(260)) })") }
        #expect(b.posts == 1 && b.cards == 1,"\(after), \(route),\(thanks): \(b.cards) cards, sent \(b.posts) times")
        await b.end()
    }
}

// An old stop or refusal is over. A new request does not carry it as its own beginning, and a text that quotes it
// says that it is over.
@MainActor @Test(arguments:["Stop, answered","Stop, in silence","Stop, by the model's stop","Stop, by the model's stop, its reply missing","Do not, answered","Do not, in silence","Stop, and the button"],
                 ["right away","a minute later","after a typed request","after a watch check","after a takeover","after a loss"])
func anOldStopIsNotPartOfTheNextRequest(old: String,between: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Look at the message"); try await b.look(); try await b.reply("It is ready.")
    let words = old.hasPrefix("Stop") ? "Stop that." : "Do not move the note."
    try await t.say(" "+words)
    let asked = t.line.creates
    switch old {
    // The model answers the request that follows its stop. The service can also leave that one without an answer.
    case "Stop, by the model's stop": try await b.modelStop(); try await b.served(asked,for:3000)
    case "Stop, by the model's stop, its reply missing": try await b.modelStop(); await b.pass(500)
    case "Stop, and the button": await b.respond("old",live:true,text:nil); try t.brain.stopTask(); await b.settle()
    default: await b.respond("old",live:true,text:old.hasSuffix("answered") ? "Understood." : nil)
    }
    try await b.served(t.line.creates,for:6000)
    switch between {
    case "a minute later": await b.pass(60_000)
    case "after a typed request": let from = t.line.creates; try await b.ask("Read the title",typed:true); try await b.served(from,for:3000)
    case "after a watch check": if try await t.brain.wake("A check is due.") { await b.respond("watch",live:false,text:"Nothing new.") }
    case "after a takeover": let from = t.line.creates; try await b.stop(.mouse); try await b.served(from,for:7000)
    case "after a loss": let count = t.lines.count; t.line.close(); try await b.reconnected(count); try await b.served(for:6000)
    default: break
    }
    let line = t.lines.count-1, item = t.line.sent.count, from = t.line.creates
    try await t.say(" Open the calendar.")
    try await b.served(from,for:9000)
    let given = b.requests(from:line,item), name = "\(old), \(between)"
    let count = t.lines.count; t.line.close(); try await b.reconnected(count); try await b.served(for:6000)
    let all = handed(t).map { $0.text.split(whereSeparator:\.isWhitespace).joined(separator:" ") }
    print("OLD \(name) | \(given.count) requests | \(given.last?.split(separator:"\n").filter { !$0.hasPrefix("{") }.joined(separator:" / ") ?? "")")
    #expect(given.count == 1,"\(name): \(given.count) requests")
    #expect(!all.contains { $0.contains(words+" Open the calendar.") },"\(name): both read as one request")
    for text in given where text.contains(words) {
        #expect(OutcomeText.closed(text),"\(name): quoted without saying that it is over: \(text.suffix(400))")
    }
    await b.end()
}

// The user says "Send it." once more after the first one ran. That is a new request. It opens a second card like the
// first one, it runs once, and no text takes it for the one that is done.
// During a hands-on pause only Tandem makes the request, when the hands are still.
@MainActor @Test(arguments:["after the answer","after a silent end","in the closing answer","while the closing answer runs","after a takeover",
                            "while the hands have paused Tandem","after a loss","after a loss and no answer"].flatMap { timing in
    (timing == "while the hands have paused Tandem" ? ["Tandem"] : ["voice","Tandem"]).map { (timing, $0) }
})
func aSecondSendItSendsAgain(when: String,route: String) async throws {
    let b = PolicyBench(), t = b.t, w = b.world, name = "\(when), \(route)"
    // Live makes the response from the words, or Tandem asks for it after the quiet.
    func begin(_ id: String,_ from: Int) async throws {
        if route == "voice" { t.delegate(id) }
        else {
            for _ in 0..<60 where t.line.creates == from { await b.pass(250) }
            try #require(t.line.creates == from + 1)
        }
        t.created(id); await b.settle()
    }
    func send(in id: String) async throws {
        try await b.send(key:false,response:id) { t.line.emit(["type":"response.completed","response":["id":id]]); await b.settle() }
    }
    try await b.start("Look at the message"); try await b.look(); try await b.reply("It is ready.")
    w.body = "Hello"
    var from = t.line.creates
    try await t.say(" Send it."); try await begin("first",from); try await send(in:"first")
    #expect(b.posts == 1 && b.cards == 1,"\(name): the first send. \(b.why())")
    var line = t.lines.count-1, item = t.line.sent.count, own = true
    func again() async throws { w.body = "Hello again"; line = t.lines.count-1; item = t.line.sent.count; from = t.line.creates; try await t.say(" Send it.") }
    switch when {
    case "after a silent end": await b.respond("closing",live:false,text:nil); await b.pass(2000); try await again()
    // This response begins after the words, so it has them and does what they ask.
    case "in the closing answer": try await again(); t.created("second"); await b.settle(); own = false
    case "while the closing answer runs":
        t.created("closing"); await b.settle(); try await again()
        t.line.emit(["type":"response.output_text.done","response_id":"closing","text":"Sent."]); t.line.emit(["type":"response.completed","response":["id":"closing"]]); await b.settle()
    case "after a takeover":
        await b.respond("closing",live:false,text:"Sent."); let before = t.line.creates
        try await b.stop(.mouse); try await b.served(before,for:7000); try await again()
    case "while the hands have paused Tandem":
        await b.respond("closing",live:false,text:"Sent."); try await b.stop(.mouse); await b.pass(500); try await again()
    case "after a loss","after a loss and no answer":
        if when == "after a loss" { await b.respond("closing",live:false,text:"Sent."); await b.pass(1000) }
        let count = t.lines.count; t.line.close(); try await b.reconnected(count); try await b.served(for:6000); try await again()
    default: await b.respond("closing",live:false,text:"Sent."); await b.pass(2000); try await again()
    }
    if own { try await begin("second",from) }
    // Tandem's request gives the words as the user's, open, and does not call them done.
    if own, route == "Tandem" {
        let text = b.requests(from:line,item).last ?? ""
        let words = text.split(separator:"\n").last { $0.contains("user's words:") || $0.contains("\"current_request\"") || $0.contains("Latest request") } ?? ""
        #expect(words.contains("Send it."),"\(name): the second one is not given as the request: \(text.suffix(700))")
        #expect(text.range(of:"already (sent|done|ran|answered)|do not (send|repeat)|not again|duplicate",options:[.regularExpression,.caseInsensitive]) == nil,
                "\(name): talks the model out of it: \(text.suffix(700))")
        if when == "while the closing answer runs" {
            // No finished response had these words, so they belong to the open request, which comes whole. The facts
            // keep the two apart: the new "Send it." stands after the action that ran.
            let facts = text.range(of:"user's words:",options:.backwards).map { text[..<$0.lowerBound] } ?? text[...]
            let after = facts.range(of:"succeeded",options:.backwards).map { facts[$0.upperBound...] }
            #expect(after?.contains("Send it.") == true,"\(name): the new words do not stand after the send that ran: \(text.suffix(900))")
        } else {
            #expect(text.components(separatedBy:"Send it. Send it.").count == 1,"\(name): both read as one request: \(text.suffix(700))")
        }
        print("AGAIN \(name) | \(text.split(separator:"\n").filter { !$0.hasPrefix("{") }.joined(separator:" / ").suffix(600))")
    }
    try await send(in:"second")
    #expect(b.posts == 2 && b.cards == 2,"\(name): \(b.cards) cards, sent \(b.posts) times. \(b.why())")
    // Then it is done too. A model that does what a text asks sends nothing more.
    await b.respond("closed",live:false,text:"Sent again.")
    line = t.lines.count-1; item = t.line.sent.count
    try await b.served(t.line.creates,for:15_000)
    let later = b.requests(from:line,item).filter(askedAgain)
    #expect(later.isEmpty,"\(name): asked for a third time: \(later.first?.suffix(700) ?? "")")
    #expect(b.posts == 2 && b.cards == 2,"\(name): afterwards \(b.cards) cards, sent \(b.posts) times")
    await b.end()
}

// A typed request can come before the model has told the user of the send. The note that quotes the older request
// says what came of it.
@MainActor @Test(arguments:["before the closing answer","while the closing answer runs","after a takeover","while the hands have paused Tandem"])
func aTypedRequestAfterASendTellsWhatRan(when: String) async throws {
    let b = PolicyBench(), t = b.t
    try await b.start("Look at the message"); try await b.look(); try await b.reply("It is ready.")
    b.world.body = "Hello"
    try await t.say(" Send it."); t.delegate("send"); t.created("send"); await b.settle()
    try await b.send(key:false,response:"send") { t.line.emit(["type":"response.completed","response":["id":"send"]]); await b.settle() }
    #expect(b.posts == 1 && b.cards == 1,"\(when): the send itself. \(b.why())")
    let line = t.lines.count-1, item = t.line.sent.count
    switch when {
    case "while the closing answer runs": t.created("closing"); await b.settle()
    case "after a takeover": let from = t.line.creates; try await b.stop(.mouse); try await b.served(from,for:7000)
    case "while the hands have paused Tandem": try await b.stop(.mouse); await b.pass(500)
    default: break
    }
    try await b.ask("Read the title",typed:true); try await b.served(t.line.creates,for:9000)
    let given = b.requests(from:line,item)
    let quoted = given.filter { $0.contains("\"previous_request\"") && $0.contains("Send it") }
    print("TYPED \(when) | \(given.count) requests | \(quoted.last?.split(separator:"\n").first { $0.contains("previous_request") } ?? "")")
    #expect(given.contains { $0.contains("Read the title") },"\(when): the typed request is missing")
    #expect(quoted.allSatisfy(OutcomeText.told),"\(when): the older request is called interrupted, without the send that ran: \(quoted.last?.suffix(700) ?? "")")
    #expect(b.posts == 1 && b.cards == 1,"\(when): \(b.cards) cards, sent \(b.posts) times")
    await b.end()
}

// A check gives the model the goal of a task again, and a goal can hold an action that has run. The rebuilt
// conversation says so beside the goal. The check says it too.
@MainActor @Test func aCheckTellsWhatRanForItsTask() throws {
    let clock = ManualClock(), board = TaskBoard(clock:clock)
    let made = board.handle(["op":"create","goal":"Send the report to Sam, then watch for the answer"],turn:.user,request:1)
    let id = try #require((made["task"] as? [String:Any])?["id"] as? String)
    board.record(id,"The card was approved and its action ran once.")
    board.approved(id,turn:1,revision:board.open[0].revision)
    _ = board.approvedRan(id,revision:board.open[0].revision)
    _ = board.handle(["op":"wait","id":id,"condition":"Sam has answered","check_seconds":1],turn:.user,request:1)
    let wake = board.wakeNote(for:board.open), seed = board.seed(limitCharacters:4000)
    #expect(seed.contains("ran on this Mac"),"the rebuilt conversation: \(seed)")
    #expect(wake.contains("Send the report") && OutcomeText.told(wake),"the check: \(wake)")
}

// "Send it." was pressed once, and the connection is lost before the model has told the user. The new connection is
// asked one time. It gets what is known: the send ran, or its outcome is unknown. Nothing is sent again.
@MainActor @Test(arguments:["succeeded","succeeded, the result is lost","unknown","unknown, the result is lost"],["voice","Tandem"])
func aLossAfterASendAsksOnceWithWhatIsKnown(result: String,route: String) async throws {
    let b = PolicyBench(), t = b.t, w = b.world, name = "\(result), \(route)", unknown = result.hasPrefix("unknown")
    try await b.start("Look at the message"); try await b.look(); try await b.reply("It is ready.")
    w.body = "Hello"
    let before = t.line.creates, count = t.lines.count
    try await t.say(" Send it.")
    if route == "voice" { t.delegate("send") } else { for _ in 0..<40 where t.line.creates == before { await b.pass(250) } }
    t.created("send"); await b.settle()
    b.unknownResult = unknown; b.loseResult = result.hasSuffix("lost")
    let old = t.line
    try await b.send(key:false,response:"send") { old.emit(["type":"response.completed","response":["id":"send"]]); await b.settle() }
    if !result.hasSuffix("lost") { t.line.close() }
    try await b.reconnected(count)
    #expect(b.posts == 1 && b.cards == 1,"\(name): the send itself. \(b.why())")
    // A model that does what a text gives as still to do.
    var seen = 0, asked = 0
    for _ in 0..<100 {
        await b.pass(250)
        guard t.line.creates > seen else { continue }
        seen = t.line.creates; asked += 1
        if b.requests(from:count,0).last.map(askedAgain) == true {
            w.body = "Hello"; t.created("later\(asked)"); try await b.send(key:false,response:"later\(asked)")
            t.line.emit(["type":"response.completed","response":["id":"later\(asked)"]]); await b.settle()
        } else { await b.respond("later\(asked)",live:false,text:"Okay.") }
    }
    let given = b.requests(from:count,0), text = given.joined(separator:"\n")
    print("LOSS \(name) | \(given.count) requests, \(b.cards) cards, sent \(b.posts) times | \(text.replacingOccurrences(of:"\n",with:" / ").suffix(1500))")
    // 4.2.4: one continuation in the spec's words. 4.2.3: the text reply to it brings one reminder, because nothing has run since the loss.
    let sentence = "The service connection was replaced while this request was in progress. The request is still open."
    #expect(given.count == 2,"\(name): \(given.count) requests. \(b.why())")
    #expect(given.first?.contains(sentence) == true && given.dropFirst().allSatisfy { !$0.contains(sentence) },"\(name): the continuation: \(text.suffix(900))")
    #expect(given.dropFirst().allSatisfy { $0.contains("Send it.") },"\(name): the reminder lacks the request: \(text.suffix(900))")
    #expect(given.allSatisfy { !askedAgain($0) },"\(name): a text without the outcome: \(text.suffix(900))")
    if unknown {
        #expect(text.range(of:"unknown|could not verify|ended early",options:[.regularExpression,.caseInsensitive]) != nil,"\(name): nothing says that the outcome is unknown: \(text.suffix(900))")
        #expect(!text.contains("1 of 1 command succeeded"),"\(name): calls it a success: \(text.suffix(900))")
    } else { #expect(text.contains("succeeded"),"\(name): nothing says that it ran: \(text.suffix(900))") }
    #expect(text.range(of:"did not run|0 inputs were posted",options:.regularExpression) == nil,"\(name): says that nothing ran: \(text.suffix(900))")
    #expect(b.posts == 1 && b.cards == 1,"\(name): \(b.cards) cards, sent \(b.posts) times")
    // The user asks for one more. That is a new request.
    let from = t.line.creates; w.body = "Hello again"
    try await t.say(" Send it.")
    if route == "voice" { t.delegate("again") } else { for _ in 0..<60 where t.line.creates == from { await b.pass(250) } }
    t.created("again"); await b.settle()
    try await b.send(key:false,response:"again") { t.line.emit(["type":"response.completed","response":["id":"again"]]); await b.settle() }
    #expect(b.posts == 2 && b.cards == 2,"\(name): asked once more, \(b.cards) cards, sent \(b.posts) times. \(b.why())")
    await b.end()
}
