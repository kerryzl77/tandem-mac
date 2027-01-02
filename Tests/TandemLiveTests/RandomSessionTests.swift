import Foundation
import Testing
@testable import TandemApp
@testable import TandemCore
@testable import TandemInput
@testable import TandemLive
@testable import TandemSession

// Long sessions in a random but fixed order. After every step the same promises hold: a send goes out once unless the
// user or the model stopped it, a stopped one never goes, no call is answered twice, and the next send works first time.
private struct Dice { var state: UInt64
    mutating func roll(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) }
    mutating func pick<T>(_ list: [T]) -> T { list[roll(list.count)] }
}
@MainActor @Test(arguments:1...60)
func aRandomSessionKeepsItsPromises(seed: Int) async throws {
    var dice = Dice(state:UInt64(seed) &* 7919)
    let b = PolicyBench(), w = b.world, t = b.t
    var trace = [String](), text = 0, paid = 0
    var failed = false
    func check(_ ok: Bool,_ what: String) {
        if !ok, !failed { failed = true; print("TAIL seed \(seed) \(what): \(b.tail())") }
        #expect(ok,"seed \(seed): \(what) after \(trace.joined(separator:" > ")). \(b.why())")
    }
    func ready() async throws {                 // The model looks before it proposes.
        if t.loop.paused { await b.pass(6500) }
        try await b.look()
    }
    try await b.start(); try await b.look()
    for _ in 0..<14 {
        let step = dice.pick(["look","click","type","send","send","send in a card","send in a card","send in a card","queue","payment","words answered","words alone","words around","words around","words around","reply","time","drop","renewal","takeover"])
        let had = b.posts, cards = b.cards, touched = w.touched.count, key = dice.roll(2) == 0
        do { switch step {
        case "look": trace.append(step); try await b.look()
        case "click":
            trace.append(step); try await ready()
            try await b.act([PolicyBench.click(.other)]); check(w.touched.count == touched+1 && b.posts == had,"the click did not run once")
        case "type":
            trace.append(step); try await ready()
            text += 1; w.body = ""; try await b.act([["do":"type","text":"text \(text)"]]); check(w.body == "text \(text)","the text did not arrive once: \(w.body)")
        case "send":
            trace.append(step); try await ready()
            text += 1; w.body = "message \(text)"; try await b.send(key:key)
            check(b.posts == had+1 && b.cards == cards+1 && w.posts.last?.last == "message \(text)","the send did not go once")
        case "send in a card":
            let what = dice.pick(["words","sound","app forward","model stop","model stop","button","escape","typed","mouse","layout","drop","words then drop","two stops"]), ms = 50*(1+dice.roll(97))
            trace.append("\(what) at \(ms)"); if what.hasSuffix("drop") { await b.pass(90_000) }; try await ready()
            text += 1; w.body = "message \(text)"
            try await b.send(key:key) {
                await b.pass(ms)
                switch what {
                case "words": try await t.say(" And one more thing.")
                case "sound": try await b.stop(.sound)
                case "app forward": w.place = w.place.app == "Muse" ? PolicyWorld.claude : PolicyWorld.muse; w.body = "message \(text)"
                case "model stop": try await b.stop(.voice)
                case "two stops": try await b.stop(.voice); try await b.stop(.voice)
                case "button": try await b.stop(.button)
                case "escape": try await b.stop(.escape)
                case "typed": try await b.stop(.typed)
                case "mouse": try await b.stop(.mouse)
                case "layout": w.second = w.second == nil ? DisplayGeometry(id:2,x:100,y:0,widthPt:100,heightPt:100,scale:1) : nil
                default:
                    if what.hasPrefix("words") { try await t.say(" And one more thing.") }
                    b.losing = true; t.line.close()
                }
                if !["words","sound","app forward","layout"].contains(what), !what.hasSuffix("drop") { check(!b.app.decision.pending,"the stop left the card open") }
            }
            if what.hasSuffix("drop") { try await b.reconnected(t.lines.count); await b.pass(500); check(b.posts <= had+1,"two sends") }
            else if ["words","sound","app forward"].contains(what) { check(b.posts == had+1 && b.cards == cards+1,"the send did not go once") }
            else {
                check(b.posts == had,"a stopped send went out")
                await b.pass(7000); check(b.posts == had,"a stopped send went out later")
            }
        case "queue":
            trace.append(step); try await ready()
            let ids = try b.queue([[PolicyBench.click(.other)],[PolicyBench.click(.more)]],in:"q\(text).\(trace.count)")
            try? await t.until("results") { ids.allSatisfy { b.replied($0) != nil } }
            check(w.touched.count == touched+2,"two queued clicks did not both run once")
        case "payment":                         // Declared by the model. No countdown, and only a Yes presses it.
            let answer = dice.pick(["silence","no","stop","yes"])
            trace.append("payment, \(answer)"); try await ready()
            text += 1; w.body = "payment \(text)"
            try await b.send(key:key,effect:"payment",details:false) {
                await b.pass(6500); check(b.posts == had,"a payment went without a Yes")
                switch answer { case "silence": break; case "stop": try await b.stop(.voice); default: b.app.bubble.answer(answer == "yes") }
            }
            paid += answer == "yes" ? 1 : 0
            check(b.posts == had+(answer == "yes" ? 1 : 0) && b.cards == cards,"the payment got a countdown or the wrong end")
        case "words answered": trace.append(step); try? await b.reply("Fine."); try await b.ask(" Something else."); try? await b.reply("Fine.")
        case "words alone": trace.append(step); try? await b.reply("Fine.")
            let sent = t.line.creates
            try await t.say(" Hm, one thing."); let asked = try await b.served(sent,for:9000); check((1...2).contains(asked),"words alone were asked \(asked) times")
        case "words around":                     // While a response is open, while the hands have paused Tandem, or cut by them.
            let around = dice.pick(PolicyBench.Around.allCases), busy = dice.roll(2) == 0, ending = dice.pick(["text","act"]), wait = 250*dice.roll(8)
            text += 1; try? await b.reply("Fine."); try await ready(); try? await b.reply("Fine.")
            trace.append("\(busy ? "act, " : "")words, \(around.rawValue)\([.correction,.early,.overtaken].contains(around) ? " with \(ending) after \(wait)" : "")")
            for said in try await b.speak(around,busy:busy,ending:ending,wait:wait," Sentence \(text) one."," Sentence \(text) two.") {
                check(said.asked == 1 && b.written(said.words) <= 1,"\"\(said.words)\" got \(said.asked) requests and was written \(b.written(said.words)) times")
            }
            check(b.posts == had,"words sent something")
            try await b.next()          // The next task is a request of the user's own.
        case "reply": trace.append(step); try? await b.reply("Fine.")
        case "time": trace.append(step); await b.pass(1000*(1+dice.roll(20)))
        case "drop": trace.append(step); await b.pass(90_000); t.line.close(); try await b.reconnected(t.lines.count); await b.pass(500)
        case "renewal":
            try? await b.reply("Fine."); await b.pass(6000)
            guard t.log.count("renewal") == 0 else { continue }
            trace.append(step); try await b.renew(.renewal)
        default:                                // After it the user asks for the next thing. With nothing open no turn would begin.
            trace.append(step); try? await b.reply("Fine."); let sent = t.line.creates
            try await b.stop(.mouse); try await b.served(sent,for:8000)
            if !b.t.loop.paused { try await b.next() }
        }
        } catch { check(false,"\(error)"); await b.end(); return }
        check(b.app.busy,"the session ended")
        check(b.posts <= b.cards+paid,"a send without a card")
        if ["look","reply","time","drop","renewal","takeover","words answered","words alone"].contains(step) {
            check(b.posts == had && w.touched.count == touched,"something ran again")
        }
    }
    for line in t.lines {
        let ids = line.sent.compactMap { $0["item"] as? Object }.filter { $0["type"] as? String == "function_call_output" }.compactMap { $0["call_id"] as? String }
        check(Set(ids).count == ids.count,"a call was answered twice: \(ids)")
    }
    try await ready(); w.body = "the last one"
    #expect(try await b.first("random","seed \(seed)",key:dice.roll(2) == 0),"seed \(seed): \(trace.joined(separator:" > "))")
    await b.end()
}
