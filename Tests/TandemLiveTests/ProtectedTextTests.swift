import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemMemory
@testable import TandemSession

// Text that went to a password field stays out of the three places that outlive the act: the conversation that a new
// connection gets, the memory file and the event log on disk. The act with the password is not always the newest one.
@MainActor @Test(arguments:["newest act","another act waits","another act waits, no result sent","on a card","tried again, never ran","tried again, refused before it ran",
    "tried again, declined on the card","the result comes after the connection ended","the keyboard left the field again"])
func aPasswordStaysOutOfHistoryMemoryAndLog(when: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tests.noindex/"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let store = try MemoryStore(directory:folder,enabled:true), secret = "Tz9-orchid-lamp", plain = "an ordinary sentence"
    let b = PolicyBench(), t = b.t
    t.loop.memory = store
    try await b.start("Sign in to the notes page"); try await b.look()
    try await t.tasks(["op":"create","goal":"Sign in to the notes page"])
    try await b.look()

    var secure = false, held = false, inside = false, refusals = 0
    t.loop.secureInput = { secure }
    let ordinary = t.dispatch
    t.dispatch = { act,approved in
        let typed = act.commands.compactMap { if case .type(let text)? = $0 { text } else { nil } }.joined()
        guard typed.contains(secret) else { return await ordinary!(act,approved) }
        inside = true
        defer { inside = false }
        guard (try? t.loop.checkInput()) != nil else { return BatchResult([.interrupted]) }
        if when.hasPrefix("the result") || when.hasSuffix("again") && when.hasPrefix("the keyboard") { secure = true }
        t.loop.guardEffect(act,approved:approved)
        for _ in 0..<200 { await Task.yield() }
        while held { await Task.yield() }
        // As the executor and the bridge report it. No key went out.
        refusals += 1
        defer { secure = false }
        if when.hasPrefix("the keyboard") { secure = false }
        let count = act.commands.count
        let result = when.hasPrefix("the keyboard") ? BatchResult(Array(repeating:.ok,count:count))
            : BatchResult([.failed]+Array(repeating:.skipped,count:count-1),note:InputFailure.protectedField.description)
        t.loop.effectFinished(result)
        if when.hasSuffix("no result sent") { b.losing = true; t.line.close() }
        return result
    }
    let pw: Object = ["do":"type","text":secret], enter: Object = ["do":"key","chord":"return"], next: Object = ["do":"type","text":plain]
    func drop() async throws { t.line.close(); try await b.reconnected(1) }
    switch when {
    case "newest act","the keyboard left the field again":
        try await b.act([pw]); try await drop()
    case "another act waits":
        let ids = try b.queue([[pw],[next]],in:"r1")
        try await t.until("both results") { ids.allSatisfy { b.replied($0) != nil } }
        try await t.drain(); try await drop()
    case "another act waits, no result sent":
        _ = try b.queue([[pw],[next]],in:"r1")
        try await t.until("the attempt") { refusals == 1 }
        b.losing = false; try await b.reconnected(1)
    case "on a card":
        try await b.act([pw,enter],effect:"external",send:["kind":"message","recipient":"Sign in","body":secret]) { #expect(b.cards == 1) }
        try await drop()
    case "tried again, never ran":
        try await b.act([pw])
        try await b.act([pw,enter],effect:"external") { await b.pass(1000); try await b.stop(.voice) }
        #expect(refusals == 1)
        try await drop()
    case "tried again, declined on the card":
        try await b.act([pw])
        try await b.act([pw,enter],effect:"external",send:["kind":"message","recipient":"Sign in","body":secret]) { await b.pass(1000); try await b.stop(.button) }
        #expect(refusals == 1)
        try await drop()
    case "tried again, refused before it ran":
        try await b.act([pw]); try await b.act([pw],frame:9999)
        #expect(refusals == 1)
        try await drop()
    default:
        held = true
        _ = try b.queue([[pw],[next]],in:"r1")
        try await t.until("the typing") { inside }
        for _ in 0..<50 { await Task.yield() }
        t.line.close(); for _ in 0..<300 { await Task.yield() }
        held = false
        try await b.reconnected(1)
    }
    try await b.look()
    try? await b.reply("The page asks for the password.")
    await b.pass(2000)

    // 1. What the new connection was given.
    let history = (t.seeds.last ?? []).joined(separator:"\n")+"\n"+t.line.messages.joined(separator:"\n")
    #expect(!history.contains(secret),"history: \(history.components(separatedBy:"\n").filter { $0.contains(secret) })")
    #expect(history.contains("Sign in to the notes page"),"control: no history")
    if when.contains("waits") { #expect(history.contains(plain),"the other act lost its text") }
    // 2. The memory file.
    let file = (try? String(contentsOf:store.file,encoding:.utf8)) ?? ""
    #expect(!file.contains(secret) && file.contains("Sign in"),"memory: \(file.prefix(600))")
    // 3. The log, written by the product's own writer from everything that was handed to it.
    let url = folder.appendingPathComponent("log.jsonl"), log = try EventLog(url:url,secret:"unused-key")
    for row in t.log.rows { log.write("local",row) }
    for line in t.lines { line.rows.forEach { log.write("receive",$0) }; line.sent.forEach { log.write("send",$0) } }
    let written = try String(contentsOf:url,encoding:.utf8)
    #expect(written.contains("Sign in"),"control: nothing in the log")
    #expect(!written.contains(secret),"log: \(written.components(separatedBy:"\n").filter { $0.contains(secret) }.map { String($0.prefix(420)) })")
    await b.end()
}

// Only the typed text of the act goes. The user's own words, the model's replies and every other act stay whole,
// also when they hold the same text or when the hidden text is a single letter.
@MainActor @Test(arguments:["the user said it","one letter"])
func hidingAPasswordChangesNothingElse(what: String) async throws {
    let secret = what == "one letter" ? "a" : "Tz9-orchid-lamp"
    let request = what == "one letter" ? "Start a small banana cake page" : "Sign in, the word is Tz9-orchid-lamp, and then tell me", reply = "I said a word about \(secret) and a cake."
    let b = PolicyBench(), t = b.t
    try await b.start(request); try await b.look()
    let ordinary = t.dispatch
    t.dispatch = { act,approved in
        guard case .type(let text)? = act.commands.first, text == secret else { return await ordinary!(act,approved) }
        t.loop.guardEffect(act,approved:approved)
        let result = BatchResult([.failed],note:InputFailure.protectedField.description)
        t.loop.effectFinished(result)
        return result
    }
    try await b.act([["do":"type","text":secret]])
    try await b.act([["do":"type","text":"a plain banana"]]); try await b.look()
    b.world.body = "A small cake for Sam"
    #expect(try await b.send(key:true))
    try await b.reply(reply)
    let secondRequest = " Again \(secret) and a banana"
    try await b.ask(secondRequest); try await b.reply("Yes, a banana.")
    t.line.close(); try await b.reconnected(1)
    let lines = t.seeds.last ?? [], history = lines.joined(separator:"\n")
    for kept in [request,secondRequest.trimmingCharacters(in:.whitespaces),reply,"Yes, a banana.","a plain banana","A small cake for Sam"] {
        #expect(history.contains(kept),"lost or changed: \(kept)")
    }
    // The act itself: its text is gone, and what became of it can still be read.
    let hidden = lines.filter { $0.hasPrefix("Action: act") && $0.contains("left out") }
    #expect(hidden.count == 1 && !hidden[0].contains("\"text\":\"\(secret)\"") && hidden[0].contains("\"status\":\"failed\"") && hidden[0].contains("Secure keyboard input is active"),"\(hidden)")
    await b.end()
}
