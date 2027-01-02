import Foundation
import Testing
@testable import TandemLive

// Robin's send ran. Sam's action was still running when the user said the next words, so Sam's record comes under them.
// The first request still names both actions, and the next one names none of them.
@MainActor @Test(arguments:["ran","cut off","words after both","no record","stopped before it began"])
func anActionKeepsItsPlaceWhenItsRecordComesLater(sam: String) throws {
    let c = Conversation(), first = "Tell Robin and Sam hello"
    func act(_ id: String) throws {
        c.called(try #require(Call(["type":"response.output_item.done","response_id":"r",
            "item":["type":"function_call","name":"act","call_id":id,"arguments":"{\"commands\":[]}"] as Object])))
        c.card("To " + id,call:id); if id == "robin" || sam != "stopped before it began" { c.started(id,hidden:false) }
    }
    c.heard(first,new:true)
    try act("robin"); c.ran("robin",["succeeded"],posted:nil,hidden:false); c.event(Conversation.record + "Robin's card. The action ran.")
    try act("sam")
    if sam != "words after both" { c.saying(after:"") }
    if sam == "ran" || sam == "words after both" { c.ran("sam",["succeeded"],posted:nil,hidden:false) }
    let record = switch sam {
    case "cut off": "Sam's card. Its outcome is unknown."
    case "stopped before it began": "Sam's card. The action did not run."
    default: "Sam's card. The action ran."
    }
    if sam != "no record" { c.event(Conversation.record + record) }
    c.heard("Open the calendar",new:true)
    let told = c.outcomeInShort(of:first)
    let last = sam == "no record" ? "result unknown." : record
    #expect(told == "Actions for it, by result: Robin's card. The action ran.; " + last,"\(told)")
    #expect(c.outcomeInShort() == "","\(c.outcomeInShort())")
}

// An act that was dropped before it began, or skipped, is no action that ran. The request is still open.
@MainActor @Test(arguments:["dropped","skipped","ran"]) func onlyWhatBeganIsToldAsAnAction(how: String) throws {
    let c = Conversation()
    c.user("Append BLUE")
    c.called(try #require(Call(["type":"response.output_item.done","response_id":"r",
        "item":["type":"function_call","name":"act","call_id":"a","arguments":"{\"commands\":[]}"] as Object])))
    let result = ["dropped":#"{"status":"interrupted","reason":"stale_response","posted_events":0}"#,"skipped":#"{"results":[{"status":"skipped"}]}"#,
                  "ran":#"{"results":[{"status":"succeeded"}]}"#][how]!
    c.sent(["type":"response.item.create","item":["type":"function_call_output","call_id":"a","output":result] as Object])
    #expect(c.outcome().isEmpty == (how != "ran") && c.outcomeInShort() == (how == "ran" ? "Actions for it, by result: succeeded." : ""))
}
