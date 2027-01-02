import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// A request whose first words turn its meaning is spoken in two or three parts, with something happening between the
// parts, at every place. Whatever Tandem then hands to the model as the user's words holds the request from its first
// word: "Do not move note 7", never "move note 7" without its start before it. And once something has run for it, the text says so.
// A request ends when a response that began after its first word has answered. What follows is a new request, and
// Tandem gives it together with the words before it, as one text or as two facts in the order they were said.
private let openings = [[" Do"," not"],[" Don","'t"],[" Ne","ver"],[" Stop,"," do not"],[" Nicht"," jetzt"]]

@MainActor private struct Script {
    let b: PolicyBench
    let name: String
    var steps = [(what: String, run: () async throws -> Void)]()
    init(_ name: String,_ b: PolicyBench,delegated: Bool) {
        self.b = b; self.name = name
        let t = b.t
        func settle() async { for _ in 0..<300 { await Task.yield() } }
        func begin(_ id: String,live: Bool) -> (String,() async throws -> Void) {
            ("response begins",{ if live { t.delegate(id) }; t.created(id); await settle() })
        }
        func call(_ id: String,_ tool: String,_ arguments: Object) -> () async throws -> Void {
            { t.line.emit(["type":"response.output_item.done","response_id":id,"item":["type":"function_call","name":tool,"call_id":"call-\(id)",
                "arguments":String(decoding:try JSONSerialization.data(withJSONObject:arguments),as:UTF8.self)]]); await settle() }
        }
        func act(_ id: String,_ spot: PolicyWorld.Spot,_ effect: String) -> () async throws -> Void {
            { let frame = t.line.frames; b.record(frame)
              try await call(id,"act",["frame_id":"f_\(frame)","commands":[PolicyBench.click(spot)],"effect":effect])() }
        }
        func text(_ id: String) -> (String,() async throws -> Void) {
            ("answer",{ t.line.emit(["type":"response.output_text.done","response_id":id,"text":"Fine."]); await settle() })
        }
        func end(_ id: String) -> (String,() async throws -> Void) {
            ("response ends",{ t.line.emit(["type":"response.completed","response":["id":id]]); await settle() })
        }
        func wait(_ ms: Int) -> (String,() async throws -> Void) { ("\(ms) ms",{ await b.pass(ms) }) }
        let answer = [begin("two",live:false),text("two"),end("two")]
        switch name {
        case "look": steps = [begin("one",live:delegated),("look",call("one","look",[:])),end("one")]+answer
        case "act": steps = [begin("one",live:delegated),("act",act("one",.other,"none")),end("one")]+answer
        case "card": steps = [begin("one",live:delegated),("card",act("one",.send,"external")),wait(2000),wait(3500),end("one")]+answer
        case "takeover": steps = [begin("one",live:delegated),("act",act("one",.other,"none")),("mouse",{ try await b.stop(.mouse) }),wait(1500),wait(5000)]+answer
        case "mute": steps = [begin("one",live:delegated),("mute",{ t.loop.setMicrophoneMuted(true); await settle() }),text("one"),end("one"),
                              ("unmute",{ t.loop.setMicrophoneMuted(false); await settle() }),wait(5000)]
        case "renewal": steps = [begin("one",live:delegated),text("one"),end("one"),("renewal",{ if t.log.count("renewal") == 0 { try? await b.renew(.renewal) } })]+answer
        default: steps = [begin("one",live:delegated),("act",act("one",.other,"none")),("loss",{ let n = t.lines.count; t.line.close(); try await b.reconnected(n) })]+answer
        }
    }
}

// One text that the model was given: where it stood and what it said.
// `line`: everything that Tandem gave on this connection, up to the request for a response that took it along.
struct Handed { let place: String, text: String, whole: String; var line = "" }
@MainActor func handed(_ t: Talk) -> [Handed] {
    func leaves(_ value: Any,_ path: String) -> [(String,String)] {
        if let text = value as? String { return [(path,text)] }
        if let list = value as? [String] { return [(path,list.joined())] }
        if let list = value as? [Any] { return list.flatMap { leaves($0,path) } }
        return (value as? Object ?? [:]).flatMap { leaves($0.value,path+"."+$0.key) }
    }
    return t.lines.flatMap { line -> [Handed] in
        var given = "", all = [Handed](), open = 0
        // A picture and the words that follow it reach the model with one request.
        func close() { for at in open..<all.count { all[at].line = given }; open = all.count }
        for event in line.sent {
            if event["type"] as? String == "response.create" { close(); continue }
            guard let item = event["item"] as? Object else { continue }
            let found = texts(item)
            if let whole = found.first?.whole { given += "\n" + whole }
            all += found
        }
        close()
        return all
    }
    func texts(_ item: Object) -> [Handed] {
        let parts = ((item["content"] as? [Object] ?? [])+(item["output"] as? [Object] ?? [])).compactMap { $0["text"] as? String }+[item["output"] as? String].compactMap { $0 }
        let all = parts.joined(separator:"\n"), kind = item["type"] as? String == "function_call_output" ? "result" : "message"
        let plain = parts.filter { (try? JSONSerialization.jsonObject(with:Data($0.utf8))) as? Object == nil }
        return (plain.isEmpty ? [] : [Handed(place:kind,text:plain.joined(separator:"\n"),whole:all)])
            + parts.compactMap { try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? Object }.flatMap { leaves($0,kind) }.map { Handed(place:$0.0,text:$0.1,whole:all) }
    }
}

// What was said after something had run stands after it, quoted in its place. That is no loose part when the quotes
// before it in the same text give the start, in order and with nothing missing, and the model also has the request in
// one piece. Returns how often the last words stand like that.
private func inOrder(_ plain: String,_ tail: String,_ request: String) -> Int {
    func bare(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace && $0 != "." } }
    let quotes = plain.matches(of:#/“([^”]*)”/#).map { bare(String($0.1)) }, end = bare(tail), all = bare(request)
    return quotes.indices.filter { at in
        guard quotes[at].hasSuffix(end), !quotes[at].contains(all) else { return false }
        return (max(0,at-2)..<max(0,at)).contains { quotes[$0...at].joined() == all }
    }.count
}

@MainActor @Test(arguments:["look","act","card","takeover","mute","renewal","loss"],[true,false])
func theModelGetsARequestFromItsFirstWord(script: String,delegated: Bool) async throws {
    let count = Script(script,PolicyBench(),delegated:delegated).steps.count
    // Before which step each part is said.
    var cuts = [[Int]]()
    for i in 0...count { for j in i...count where j > i || i == 0 { cuts.append([i,j]) } }
    for i in 0..<count-1 { cuts.append([i,i+1,i+2]); cuts.append([i,i+1,count]) }
    var found = [String:Int]()
    for (n,cut) in cuts.enumerated() {
        let b = PolicyBench(), t = b.t, w = b.world
        try await b.start(); try await b.look(); w.body = "Hello"
        if n % 2 == 0 { try await b.reply("Robin has it.") }
        let opening = openings[n % openings.count], tail = "move note \(n+1)"
        let parts = cut.count == 3 ? opening+[" \(tail)."] : n % 3 == 0 ? [opening[0],opening[1]+" \(tail)."] : [opening.joined()," \(tail)."]
        let request = (opening.joined()+" "+tail).trimmingCharacters(in:.whitespaces)
        let play = Script(script,b,delegated:delegated)
        var trace = [String](), said = 0, ran = 0, before = 0
        for at in 0...count {
            while said < cut.count, cut[said] == at { trace.append("\"\(parts[said])\""); try await t.say(parts[said]); said += 1; if said == 1 { before = w.touched.count+b.posts } }
            guard at < count else { break }
            trace.append(play.steps[at].what)
            try await play.steps[at].run()
            // What ran for this request: its response began after the first part.
            if cut[0] == 0, w.touched.count+b.posts > before { ran = 1 }
        }
        // Did an answer to the first words end before the last ones were said?
        var began = -1, spoke = false, ended = false
        for (at,step) in play.steps.enumerated() where at < cut.last! {
            switch step.what {
            case "response begins": began = at; spoke = false
            case "answer": spoke = true
            case "response ends": if spoke, cut.contains(where:{ $0 <= began }) { ended = true }
            default: break
            }
        }
        await b.silence()
        try await b.served(t.line.creates,for:9000)
        let n0 = t.lines.count
        t.line.close(); try await b.reconnected(n0); try await b.served(for:6000)       // The next connection's history.
        var wrong = [String]()
        for text in handed(t) {
            let plain = text.text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            func times(_ words: String) -> Int { plain.lowercased().components(separatedBy:words.lowercased()).count-1 }
            guard times(tail) > 0 else { continue }
            if ended {
                // In a note the names of the fields give the order.
                func ordered(_ text: String) -> Bool {
                    var rest = text.lowercased()[...]
                    for piece in [opening[0],opening[1],tail].map({ $0.trimmingCharacters(in:.whitespaces).lowercased() }) {
                        guard let at = rest.range(of:piece) else { return false }
                        rest = rest[at.upperBound...]
                    }
                    return true
                }
                let note = text.place.contains("."), all = text.whole.lowercased()
                if !ordered(plain), !(note && opening.allSatisfy { all.contains($0.trimmingCharacters(in:.whitespaces).lowercased()) }) { wrong.append("ALONE \(text.place): \(plain.suffix(200))") }
            } else if times(tail) != times(request) + (text.line.split(whereSeparator:\.isWhitespace).joined(separator:" ").lowercased().contains(request.lowercased()) ? inOrder(plain,tail,request) : 0) { wrong.append("PART \(text.place): \(plain.replacingOccurrences(of:request,with:"(whole)",options:.caseInsensitive).range(of:tail,options:.caseInsensitive).map { String(plain.replacingOccurrences(of:request,with:"(whole)",options:.caseInsensitive)[..<$0.upperBound].suffix(150)) } ?? "")") }
            let facts = text.whole.replacingOccurrences(of:"no work has run",with:"")
            if ran > 0, !ended, facts.range(of:#"\b(ran|succeeded|posted|has run|inputs?)\b"#,options:[.regularExpression,.caseInsensitive]) == nil {
                wrong.append("RAN \(text.place): \(plain.suffix(200))")
            }
        }
        for what in Set(wrong.map { String($0.prefix { $0 != ":" }) }) { found[what,default:0] += 1 }
        #expect(wrong.isEmpty,"\(script), \(delegated ? "Live's response" : "Tandem's response"), \(trace.joined(separator:" | ")): \(wrong.prefix(2).joined(separator:" ; "))")
        await b.end()
    }
    print("WHOLE \(script), \(delegated ? "Live" : "Tandem") | \(cuts.count) orders | \(found.map { "\($0.value) \($0.key)" }.sorted().joined(separator:" ; "))")
}
