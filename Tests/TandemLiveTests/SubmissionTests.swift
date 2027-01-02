import Foundation
import Testing
import TandemCore

// The second opinion request and its wire tests were retired together.
// Exercise the real tool decoder and review eligibility before dispatch.
@Test(arguments:[
    ("message",true), ("assistant",true), ("answer",true), ("attachment",true), ("repeat",true),
    ("commandReturn",true), ("controlReturn",true), ("trailingWait",true),
    ("unclear",true), ("conflict",true), ("consequential",true), ("edit",false), ("clarify",true),
    ("explicit",false), ("mixedReview",false), ("unknownReview",false), ("noReview",true),
    ("noIntent",true), ("neither",false), ("nullIntent",true), ("invalidAuthority",true),
    ("modifiedSpace",true), ("unknownKind",true), ("missingWindow",true), ("blankRecipient",true),
    ("missingRecipient",true), ("missingWindowConflict",true), ("missingRecipientConsequential",true),
    ("double",false), ("right",false), ("twoClicks",false), ("clickAndKey",false),
    ("type",false), ("typeAndReturn",false), ("typeAndClick",false), ("taggedShortcut",true),
    ("empty",false), ("waitOnly",false), ("leadingWait",false), ("malformedKey",false),
    ("missingCoordinate",false), ("invalidTail",false), ("wrongButton",false),
    ("nullReview",false), ("noReviewConflict",true)
])
func ordinarySubmissionContract(route:String, eligible:Bool) throws {
    let click = ["do":"click","x":20,"y":30] as [String:Any]
    let enter = ["do":"key","chord":"return"]
    let type = ["do":"type","text":"draft"]
    let wait = ["do":"wait","ms":80] as [String:Any]
    var commands = [click]
    var send:[String:Any] = ["kind":"message","authority":"ordinary","window_only":false,
                             "recipient":"Example","body":"draft"]
    var call:[String:Any] = ["frame_id":"f","review":"routine_send"]
    switch route {
    case "message": break
    case "assistant","attachment":
        send["kind"] = route
        send["body"] = nil
        if route == "assistant" { send["recipient"] = "Codex" }
    case "answer": send["kind"] = route; commands = [enter]
    case "repeat": send["kind"] = route; commands = [["do":"key","chord":"space"]]
    case "commandReturn": commands = [["do":"key","chord":"command+enter"]]
    case "controlReturn": commands = [["do":"key","chord":"ctrl+return"]]
    case "trailingWait": commands = [click,wait]
    case "unclear","conflict","consequential","invalidAuthority": send["authority"] = route
    case "edit","clarify","unknownKind": send["kind"] = route
    case "explicit","unknownReview": call["review"] = route
    case "mixedReview": call["needs_confirmation"] = true
    case "nullReview": call["review"] = NSNull()
    case "noReviewConflict":
        call["review"] = nil
        send["authority"] = "conflict"
    case "noReview","neither": call["review"] = nil
    case "noIntent","nullIntent": break
    case "missingWindow": send["window_only"] = nil
    case "missingRecipient": send["recipient"] = nil
    case "missingWindowConflict":
        send["window_only"] = nil
        send["authority"] = "conflict"
    case "missingRecipientConsequential":
        send["recipient"] = nil
        send["authority"] = "consequential"
    case "blankRecipient": send["recipient"] = "  "
    case "double": commands[0]["count"] = 2
    case "right": commands[0]["button"] = "right"
    case "wrongButton": commands[0]["button"] = "dummy"
    case "twoClicks": commands = [click,click]
    case "clickAndKey": commands = [click,enter]
    case "type": commands = [type]
    case "typeAndReturn": commands = [type,enter]
    case "typeAndClick": commands = [type,click]
    case "modifiedSpace": commands = [["do":"key","chord":"cmd+space"]]
    // The primary model chooses the shortcut. Eligibility checks the tagged
    // single activation, without claiming this chord sends in any given app.
    case "taggedShortcut": commands = [["do":"key","chord":"cmd+w"]]
    case "empty": commands = []
    case "waitOnly": commands = [wait]
    case "leadingWait": commands = [wait,click]
    case "malformedKey": commands = [["do":"key","chord":"cmd+cmd+return"]]
    case "missingCoordinate": commands[0]["y"] = nil
    case "invalidTail": commands = [click,["do":"wait","ms":"invalid"]]
    default: Issue.record("Unknown case")
    }
    call["commands"] = commands
    if route == "nullIntent" { call["send"] = NSNull() }
    else if route != "noIntent" && route != "neither" { call["send"] = send }
    let act = try JSONDecoder().decode(Act.self,from:JSONSerialization.data(withJSONObject:call))
    switch route {
    case "commandReturn": #expect(act.commands == [.key(["cmd","return"])])
    case "controlReturn": #expect(act.commands == [.key(["control","return"])])
    case "attachment": #expect(act.send?.kind == .attachment && act.send?.body == nil)
    case "repeat": #expect(act.send?.kind == .message && act.isOrdinarySubmission)
    case "nullReview","mixedReview","unknownReview": #expect(act.review == .invalid)
    case "taggedShortcut": #expect(act.commands == [.key(["cmd","w"])])
    case "invalidAuthority","unknownKind": #expect(act.send?.kind == .message)
    case "nullIntent": #expect(act.send == nil)
    case "wrongButton","missingCoordinate","malformedKey": #expect(act.commands == [nil])
    case "invalidTail": #expect(act.commands == [.click(x:20,y:30,button:.left,count:1),nil])
    default: break
    }
    #expect(act.isOrdinarySubmission == eligible)
}
