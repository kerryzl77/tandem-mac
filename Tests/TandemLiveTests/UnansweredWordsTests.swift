import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// The user speaks and the connection ends. Words that nobody answered get exactly one response and, if
// it is text only after a drop, one reminder. Words that were answered get none, whatever Tandem was doing. The model here answers every request it is sent, once.
private let words = " And tell Sam as well."

@MainActor @Test(arguments:["after a finished act","during a card","during an act","after the answer","after a takeover"],["drop","renewal","two drops at once"])
func wordsBeforeALossAreAnsweredOnce(moment: String,loss: String) async throws {
    // Heard a while before, said right before the loss, or a response to them had begun and said nothing yet.
    for how in loss == "renewal" ? ["heard","answered"] : ["heard","in pieces","just before","response begun","answered"] {
        let answered = how == "answered"
        let b = PolicyBench(), w = b.world, t = b.t
        try await b.start(); try await b.look()
        w.body = "Hello"
        let cut = !answered && loss != "renewal", name = "\(moment), \(loss), \(how)"
        var spoken = 0                                                  // Requests on this connection before the words.
        func say() async throws {
            spoken = t.line.creates
            if how == "just before" { t.line.emit(["type":"session.input_transcript.delta","delta":words]); return }
            if how == "in pieces" { for piece in [" And"," tell"," Sam"," as"," well."] { try await t.say(piece); await b.pass(100) } } else { try await t.say(words) }
            if how == "response begun" { t.delegate("begun"); t.created("begun"); try await t.drain() }
        }
        switch moment {
        case "after a finished act":
            try await b.act([PolicyBench.click(.other)]); try await say()
        case "during a card":
            try await b.send(key:false) {
                await b.pass(1300); try await say()
                if cut { b.losing = true; t.line.close() }
            }
        case "during an act":
            let ordinary = t.dispatch
            var held = true, inside = false
            t.dispatch = { act,approved in inside = true; while held { await Task.yield() }; return await ordinary!(act,approved) }
            let ids = try b.queue([[PolicyBench.click(.other)]],in:"busy")
            try await t.until("the act") { inside }
            t.line.emit(["type":"session.input_transcript.delta","delta":words])
            try await t.until("the words") { t.line.rows.contains { $0["delta"] as? String == words } || t.brain.since.count > 0 }
            for _ in 0..<200 { await Task.yield() }
            spoken = t.line.creates
            if cut { t.line.close(); for _ in 0..<300 { await Task.yield() } }
            held = false
            if !cut { try await t.until("the result") { b.replied(ids[0]) != nil }; try await t.drain() }
        case "after a takeover":                                        // The hands are still on the Mac when the connection ends.
            try await b.stop(.mouse); try await say()
        default:
            try await b.reply("Robin has it."); try await say()
        }
        var asked = 0
        if answered {
            // Live opens a response for the words and the model answers. Then everything is quiet.
            t.delegate("sam"); t.created("sam")
            t.line.emit(["type":"response.output_text.done","response_id":"sam","text":"Sam knows too."])
            t.line.emit(["type":"response.completed","response":["id":"sam"]])
            try await t.drain()
            _ = try await b.served(spoken,for:8000)
        } else if loss == "renewal" {
            // The request before the words is answered first. That response begins after them and may answer them too.
            if moment != "after the answer" {
                let had = t.answers.count
                t.created("old"); t.line.emit(["type":"response.output_text.done","response_id":"old","text":"Sam knows too."])
                t.line.emit(["type":"response.completed","response":["id":"old"]]); try await t.drain()
                asked = t.answers.count > had ? 1 : 0
            }
            asked += try await b.served(spoken)
        }
        switch loss {
        case "renewal": try await b.renew(.renewal)
        default:
            if !cut || !["during a card","during an act"].contains(moment) { t.line.close() }
            try await b.reconnected(1)
            if loss == "two drops at once" { t.line.close(); try await b.reconnected(2) }
        }
        let first = asked
        asked += try await b.served()
        let history = (t.seeds.last ?? []).joined(separator:"\n"), told = t.line.messages.joined(separator:"\n").components(separatedBy:"tell Sam as well").count-1
        print("WORDS \(name) | before the change \(first), after it \(asked-first) | in the history \(history.contains("tell Sam as well")), told \(told) times | posts \(b.posts), cards \(b.cards)")
        if answered { #expect(asked == 0,"\(name): asked \(asked) times again") }
        else if loss == "renewal" && moment != "after the answer" { #expect((1...2).contains(first) && asked == first,"\(name): \(first), then \(asked-first)") }
        // The model's answer here is text only. After a drop before the answer one reminder follows it (4.2.3), also after two drops.
        else { #expect(asked == (cut ? 2 : 1),"\(name): asked \(asked) times") }
        #expect(history.contains("tell Sam as well") && told == (cut ? 2 : 1),"\(name): told \(told) times")
        #expect(b.posts <= 1 && w.touched.filter { $0 == .other }.count <= 1,"\(name): the act ran again")
        await b.end()
    }
}

// Whether a text says that something ran, in whatever words.
enum OutcomeText {
    // Whether it says that a request is over.
    static func closed(_ text: String) -> Bool {
        let text = text.replacingOccurrences(of:"No assistant has responded",with:"")
        return text.range(of:#"\b(answered|stopped|ended|over|finished|responded|cancelled)\b"#,options:.regularExpression) != nil
    }
    static func told(_ text: String) -> Bool {
        var text = text
        for none in ["no work has run","none of its actions ran","did not run"] { text = text.replacingOccurrences(of:none,with:"") }
        return text.range(of:#"\b(ran|succeeded|has run)\b"#,options:[.regularExpression,.caseInsensitive]) != nil
    }
}

// The same promise around the user's hands and an open answer. Every sentence is a text of its own. The model answers
// each request once, so the number of requests after a sentence is the number of answers the sentence gets.
extension PolicyBench {
    enum Around: String, CaseIterable {
        case correction = "correction while the model answers the words before a takeover"
        case early = "correction before the answer to the words before a takeover begins"
        case overtaken = "correction while the model answers", paused = "while the user's hands have paused Tandem"
        case middle = "takeover in mid-sentence", before = "takeover after the sentence"
    }
    // Sentences said, and how many requests the model got after each.
    func speak(_ around: Around,busy: Bool,ending: String = "text",wait: Int = 0,_ first: String,_ second: String) async throws -> [(words: String,asked: Int)] {
        let ordinary = t.dispatch
        var held = busy, inside = false
        defer { held = false; t.dispatch = ordinary }
        if busy {
            t.dispatch = { act,approved in inside = true; while held { await Task.yield() }; return await ordinary!(act,approved) }
            _ = try queue([[Self.click(.other)]],in:"busy\(t.line.sent.count)")
            try await t.until("the act") { inside }
        }
        func say(_ words: String) async { t.line.emit(["type":"session.input_transcript.delta","delta":words]); for _ in 0..<300 { await Task.yield() } }
        func hands() async throws { try await stop(.mouse); held = false; for _ in 0..<300 { await Task.yield() } }
        var from = t.line.creates
        switch around {
        case .paused:
            try await hands(); from = t.line.creates; await say(first)
            return [(first,try await served(from,for:9000))]
        case .before:
            await say(first); try await hands()
            return [(first,try await served(from,for:9000))]
        case .middle:
            let cut = first.index(first.startIndex,offsetBy:first.count/2)
            await say(String(first[..<cut])); try await hands(); from = t.line.creates; await say(String(first[cut...]))
            return [(first,try await served(from,for:9000))]
        case .correction, .early:
            await say(first); try await hands()
        case .overtaken:
            await say(first); held = false
        }
        // The app asks once the user is quiet. The model has begun its answer when the correction comes.
        for _ in 0..<36 where t.line.creates == from { await pass(250) }
        await pass(250)
        let asked = t.line.creates-from
        guard asked > 0 else { return [(first,0)] }
        let id = "open\(t.line.sent.count)"
        if around == .early { await pass(wait); from = t.line.creates; await say(second) }
        t.created(id); for _ in 0..<300 { await Task.yield() }
        if around != .early { await pass(wait); from = t.line.creates; await say(second) }
        let had = t.answers.count
        if ending == "act" {
            t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":"act","call_id":"call-\(id)",
                "arguments":String(decoding:try JSONSerialization.data(withJSONObject:["frame_id":"f_\(t.line.frames)","commands":[Self.click(.more)],"effect":"none"] as Object),as:UTF8.self)]])
        } else { t.line.emit(["type":"response.output_text.done","response_id":id,"text":"Opened."]) }
        t.line.emit(["type":"response.completed","response":["id":id]])
        for _ in 0..<300 { await Task.yield() }
        // A response that began after the words had them from the service. Its answer is theirs if the user gets it.
        let answered = around == .early && ending == "text" && t.answers.count > had ? 1 : 0
        return [(first,asked),(second,answered+(try await served(from,for:9000)))]
    }
    // How often a sentence was given to the model as something still to do. Notes beside a picture do not count.
    // A later message may repeat an answered sentence as the start of a longer request. It then holds what the
    // answer was or that an action ran, and newer words follow the sentence.
    func written(_ words: String) -> Int {
        let plain = words.trimmingCharacters(in:.whitespaces)
        return t.lines.flatMap(\.messages).filter { text in
            guard let last = text.range(of:plain,options:.backwards) else { return false }
            let served = ["Opened.","Sam knows too.","Fine.","Robin has it."].contains(where:text.contains) || OutcomeText.told(text)
            return !served || !text[last.upperBound...].contains(where:\.isLetter)
        }.count
    }
}

@MainActor @Test(arguments:PolicyBench.Around.allCases,["nothing running","during an act","during an act after an answer"])
func everySentenceIsAnsweredOnceAroundATakeover(around: PolicyBench.Around,during: String) async throws {
    let busy = during != "nothing running"
    for ending in [.correction,.early,.overtaken].contains(around) ? ["text","act"] : ["text"] {
        let b = PolicyBench()
        try await b.start(); try await b.look()
        if during != "during an act" { try await b.reply("Robin has it.") }
        let said = try await b.speak(around,busy:busy,ending:ending," Open the document."," Wait, leave it closed and tell me its name.")
        let name = "\(around.rawValue), \(during), \(ending)"
        print("AROUND \(name) | \(said.map { "\($0.asked) asked, \(b.written($0.words)) written" }.joined(separator:" ; "))")
        for (n,sentence) in said.enumerated() {
            #expect(sentence.asked == 1,"\(name): sentence \(n+1) got \(sentence.asked) requests")
            #expect(b.written(sentence.words) <= 1,"\(name): sentence \(n+1) was written \(b.written(sentence.words)) times")
        }
        await b.end()
    }
}
