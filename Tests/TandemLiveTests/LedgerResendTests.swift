import Foundation
import Testing
import TandemCore
@testable import TandemSession

private func proposal(_ kind: String = "message", effect: String? = "external",
                      authority: String = "ordinary", action: String = "key") throws -> Act {
    let key = ["do":"key", "chord":"return"]
    var packet: [String:Any] = ["frame_id":"fresh","commands":[key]]
    if let effect { packet["effect"] = effect }
    else { packet["review"] = "routine_send" }
    if kind != "absent" { packet["send"] = ["kind":kind,"authority":authority] }
    switch action {
    case "batch": packet["commands"] = [key,key]
    case "edit": packet["commands"] = [["do":"type","text":"Ready"]]
    case "mixed": packet["review"] = "routine_send"
    default: break
    }
    return try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:packet))
}

// Send a message in the real session, lose the connection, and propose the next one with no
// new claim in the packet. It opens its card on the first proposal. The card and the result say
// when a message like it was already posted, and never otherwise.
@MainActor private func resend(next: (to:String,body:String) = ("Rowan","Ready at 3."), kind: String = "message", key: String? = nil,
                               drop: Bool = true, sent: Bool = true, asked: Bool = true, readable: Bool = true) async throws -> (card:String,verdict:String,posts:Int) {
    let w = Withdrawal(readable:readable), t = w.t
    defer { t.loop.stop() }
    if sent { w.beforePress = {} }
    w.box.to = "Rowan"; w.box.body = "Ready at 3."
    try await w.start(source:"button",request:"Send it")
    w.kind = kind
    try await w.propose()
    try #require(w.cards.count == 1 && w.box.posts.count == (sent ? 1 : 0))
    if drop { try await t.drop(); t.line.legacyActions = false }
    if asked { try await t.loop.submit("Send it again") }
    try await t.look("fresh")
    w.box.to = next.to; w.box.body = next.body
    let before = w.box.posts.count
    try await w.propose(key:key)
    #expect(w.cards.count == 2,"\(w.verdict)")
    return (w.cards.last ?? "",w.verdict,w.box.posts.count - before)
}
private let fact = "A message like this was already posted at"

@MainActor @Test(arguments:["same", "clickInstead", "afterNotice", "filesOnly", "bodyAndFiles", "otherDraft",
                 "assistant", "answer", "reusable"])
func warnedResendIsScoped(_ route: String) async throws {
    let result = try await resend(next:route == "otherDraft" ? ("Alex","A separate request") : ("Rowan","Ready at 3."),
        kind:["assistant","answer"].contains(route) ? route : "message",key:route == "clickInstead" ? nil : "return",
        drop:route != "reusable",asked:route != "afterNotice")
    #expect(result.posts == 1)
    #expect(result.card.contains(fact) == (route != "otherDraft"))
    #expect(result.verdict.contains(fact) == (route != "otherDraft"))
}

@MainActor @Test(arguments:["noAttempt","unapproved","alreadyDelivered","noEffect","newAttempt","secondDrop",
                 "ambiguous","opaqueOther","partialEdit","capacity","changedBody","format","lostBody",
                 "renamed","lostAddress","gainedAddress","fileLost","fileAdded","fileCase","fileOrder",
                 "fileDuplicate","unverified","emptyFiles","blank","addressOnly","modelOnly"])
func warnedResendRequiresExactEvidence(_ route: String) async throws {
    // A send the user stopped was never posted, so nothing is said about it.
    let stopped = ["noAttempt","unapproved","noEffect"].contains(route)
    let hidden = ["opaqueOther","lostBody","unverified","modelOnly","emptyFiles"].contains(route)
    let next = switch route {
    case "changedBody": ("Rowan","Ready at 4.")
    case "format": ("Rowan","ready at 3")
    case "renamed": ("R.","Ready at 3.")
    default: ("Rowan","Ready at 3.")
    }
    let result = try await resend(next:next,drop:route != "alreadyDelivered",sent:!stopped,asked:route != "ambiguous",readable:!hidden)
    #expect(result.posts == 1)
    #expect(result.card.contains(fact) == !(stopped || ["changedBody","renamed"].contains(route)))
}

@Test(arguments:["payment","deletion","security","unknown","none","legacy","mixed","absent",
                 "unclear","conflict","consequential","edit","clarify","batch","type","ordinary"])
func warnedResendRejectsIneligiblePackets(_ route: String) throws {
    // What the packet declares picks the path. Only a declared payment or deletion asks for a Yes.
    let act = switch route {
    case "legacy": try proposal(effect:nil)
    case "unclear","conflict","consequential": try proposal(authority:route)
    case "absent","edit","clarify": try proposal(route)
    case "mixed","batch": try proposal(action:route)
    case "type": try proposal(action:"edit")
    case "ordinary": try proposal()
    default: try proposal(effect:route)
    }
    switch route {
    case "payment","deletion": #expect(act.review == .explicit)
    case "security","mixed": #expect(act.review == .invalid)
    case "absent": #expect(act.review == .countdown)
    case "batch","type","edit": #expect(act.review == .routine_send && !act.isOrdinarySubmission)
    default: #expect(act.review == .routine_send && act.isOrdinarySubmission)
    }
}

@MainActor @Test(arguments:["draft", "address", "file", "anotherAttempt", "full", "cancelled"])
func warnedResendRechecksAtDispatch(_ route: String) async throws {
    // A third identical message still opens its own card and presses once.
    let w = Withdrawal(), t = w.t
    defer { t.loop.stop() }
    w.beforePress = {}
    try await w.start(source:"button")
    try await w.propose()
    for n in 2...3 {
        try await t.look("again\(n)")
        if n == 3, route == "cancelled" { w.stopEvery = true }
        try await w.propose()
        #expect(w.cards.count == n && w.cards.last?.contains(fact) == true)
    }
    #expect(w.box.posts.count == (route == "cancelled" ? 2 : 3))
}
