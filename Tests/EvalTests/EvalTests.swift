import AppKit
import TandemInput
import Testing
@testable import EvalKit

@Test func manifestCoverage() throws {
    let tasks = try Spec.load()
    #expect(tasks.map(\.id) == Array(1...24))
    for spec in tasks {
        #expect(!spec.apps.isEmpty && !spec.text.isEmpty && !spec.verifier.isEmpty && !spec.cleanup.isEmpty)
        #expect((1...300).contains(spec.seconds))
        #expect(!spec.text.contains("{twoWeeks}"))
    }
    #expect(tasks.filter { $0.seconds == 300 }.map(\.id) == [3, 9, 11, 12, 15, 16, 17, 19, 21, 22, 24])
    #expect(tasks.filter { $0.wav == true }.map(\.id) == [15, 20])
}

@Test func orderedFixture() {
    let scroll = ["type":"fixture.scroll", "row":149, "lastRow":162] as [String:Any]
    let click = ["type":"fixture.click", "button":"medium"]
    #expect(fixturePass([scroll, click], row: 150, button: "medium").0)
    #expect(!fixturePass([click, scroll], row: 150, button: "medium").0)
    #expect(fixturePass([scroll, click], row: 149, button: "medium").1 == 1)
    #expect(fixturePass([scroll, click], row: 150, button: "large").1 == 1)
}

@Test func countRequestsAndCost() {
    var meter = Meter()
    meter.observe("send", ["type":"POST"], now: 1)
    meter.observe("local", ["type":"request"], now: 2)
    meter.observe("send", ["type":"response.create"], now: 2)
    meter.observe("receive", ["type":"response.output_item.done", "item":[
        "type":"function_call","call_id":"c","name":"act","arguments":"{}"]], now: 3)
    meter.observe("receive", ["type":"response.completed", "usage":["input_tokens":1000,"output_tokens":100]], now: 4)
    meter.observe("local", ["type":"answer"], now: 5)
    meter.observe("local", ["type":"end"], now: 61)
    #expect(abs(meter.usd - 0.0715) < 0.000001)
    #expect(meter.calls == 1 && meter.seconds == 3 && meter.duration == 60 && meter.missing == 0)
}

@Test func typedCreateAndItsDelegationCountOnce() {
    var meter = Meter()
    meter.observe("send", ["type":"response.create"], now: 1)
    meter.observe("receive", ["type":"session.delegation.created"], now: 2)
    meter.observe("receive", ["type":"response.completed","usage":["input_tokens":6739,"output_tokens":5]], now: 3)
    #expect(meter.missing == 0 && meter.records == 1)
    meter.observe("send", ["type":"response.create"], now: 4)
    meter.observe("receive", ["type":"session.input_transcript.delta","delta":"Stop"], now: 5)
    meter.observe("receive", ["type":"session.delegation.created"], now: 6)
    #expect(meter.missing == 2)
}

@Test func delegatedUsageCannotMaskMissingResponses() {
    var meter = Meter()
    meter.observe("local", ["type":"request","source":"wav"], now: 1)
    meter.observe("receive", ["type":"session.delegation.created"], now: 2)
    meter.observe("receive", ["type":"response.completed","usage":["input_tokens":1000,"output_tokens":0]], now: 3)
    #expect(meter.missing == 0) // The first delegation belongs to the recording.
    meter.observe("receive", ["type":"session.delegation.created"], now: 4)
    meter.observe("receive", ["type":"response.cancelled","usage":["input_tokens":2000,"output_tokens":0]], now: 5)
    #expect(meter.records == 2 && abs(meter.usd - 0.003) < 0.000001)
    meter.observe("send", ["type":"response.create"], now: 6)
    #expect(meter.missing == 1)
    meter.observe("receive", ["type":"response.failed"], now: 7)
    meter.observe("receive", ["type":"response.incomplete"], now: 8)
    #expect(meter.missing == 2)
}

@Test func groundedValues() {
    #expect(overlaps("Population: 123,456", "123456 people", pattern: #"\b\d{6}\b"#))
    #expect(!overlaps("10 min", "30 min", pattern: #"\b\d+ min"#))
    #expect(!allBold(NSAttributedString(string: "regular")))
}

@Test @MainActor func windowTransitionAndPrivateShortcut() {
    var h = WindowHistory(prior: [7])
    #expect(h.claim(id:7,observedNew:true) == false)
    #expect(h.claim(id:8,observedNew:false) == false)
    #expect(h.claim(id:8,observedNew:true) == true)
    #expect(h.claim(id:8,observedNew:false) == true)
    #expect(Browser.privateShortcut(.key(["shift","cmd","n"])))
    #expect(!Browser.privateShortcut(.key(["cmd","n"])))
}

@Test func independentWebEvidence() throws {
    let spec = try #require(Spec.load().first { $0.id == 15 })
    func score(_ answer: String, heading: String? = nil, body: String = "Example Domain documentation examples") -> Evidence {
        Evidence.web(spec,title:"Example Domain",host:"example.com",body:body,answer:answer,heading:heading)
    }
    #expect(score("The page has no visible heading.").passed)
    #expect(!score("Example Domain").passed)
    #expect(!score("No heading",body:"Loading").passed)
    #expect(score("The heading is Example Domain",heading:"Example Domain").passed)
    #expect(!score("There is no heading",heading:"Example Domain").passed)
}

@Test func listRequiresAnActualChange() {
    let before = shoppingList("1. First\n2. second\n3. Third\n4. fourth")
    let after = shoppingList("First\noat milk\nThird\nfourth")
    #expect(changedSecond(before,after,to:"oat milk"))
    #expect(!changedSecond(after,after,to:"oat milk"))
    #expect(!changedSecond([],after,to:"oat milk"))
}

@Test func heldOutEvidenceDistinguishesSources() throws {
    let tasks = try Spec.load()
    let spec = try #require(tasks.first { $0.id == 19 })
    let text = "13-inch MacBook Air $1,200"
    #expect(!Evidence.web(spec,title:"",host:"other.test",body:text,answer:text).passed)
    #expect(Evidence.web(spec,title:"",host:"www.apple.com",body:text,answer:text).passed)
    #expect(!Evidence.web(spec,title:"",host:"www.apple.com",body:text,answer:"$999").passed)
}

@Test func lastWindowMayTerminateBeforeAXRead() {
    #expect(exitAction(terminated:true,windows:nil) == .done)
    #expect(exitAction(terminated:false,windows:nil) == .retry)
    #expect(exitAction(terminated:false,windows:0) == .terminate)
    #expect(exitAction(terminated:false,windows:1) == .done)
}

@Test func tiedNonstopRowsAndDiagnostics() throws {
    // Regression based on the two displayed rows in the fixture.
    let date = try #require(Calendar.current.date(from:DateComponents(year:2027,month:1,day:3)))
    let first = try #require(FlightRow("7:30 AM – 1:45 PM United 4 hr 15 min SFO–MSY Nonstop $439"))
    let second = try #require(FlightRow("11:59 PM – 6:16 AM+1 United 4 hr 17 min SFO–MSY Nonstop $439"))
    let cheaper = try #require(FlightRow("Delta 7:30 AM – 4:05 PM 1 stop $216"))
    let more = try #require(FlightRow("Alaska 7:30 AM – 4:05 PM Nonstop $600"))
    let rows = [first,second,cheaper,more]
    func match(_ text:String,_ page:String = "Sun, Jan 3 SFO MSY") -> (Evidence,String) {
        verifyFlight(rows:rows,body:page,answer:text,date:date)
    }
    let actual = "United nonstop $439 one way\n7:30 AM–1:45 PM\n11:59 PM–6:16 AM the next day. Cheapest from $439."
    #expect(match(actual).0.passed)
    #expect(match("United $439 7:30 am - 6:16 am").1.contains("arrival"))
    #expect(match("United $439 7:30 pm - 1:45 pm").1.contains("departure"))
    #expect(match("Alaska $439 7:30 AM - 1:45 PM").1.contains("carrier"))
    #expect(match("Alaska $600 7:30 am - 4:05 pm").1.contains("lowest price"))
    #expect(match("Delta $216 7:30 AM - 4:05 PM 1 stop").1.contains("stops"))
    #expect(match(actual,"Jan 30 SFO MSY").1.contains("date"))
    #expect(match(actual,"Jan 3 SFO SEA").1.contains("route"))
    #expect(FlightRow("From 439 US dollars. Nonstop flight with United Airlines. Leaves at 7:30 AM and arrives at 1:45 PM.") == first)
    #expect(FlightRow("Cheapest $439. Nonstop. Jan 3") == nil)
    #expect(FlightRow("United 9:00 AM 2:00 PM nonstop $201 Alaska 8:00 AM 3:35 PM nonstop $300") == nil)
    let priceOnly = verifyFlight(rows:rows,body:"San Francisco Seattle Jan 3",answer:"$439",date:date,priceOnly:true)
    #expect(priceOnly.0.passed)
}

@Test func discardOnlyOwnedListAfterReplacement() {
    let initial = shoppingList("Bread\nMilk\nEggs\nApples")
    let final = "Bread\noat milk\nEggs\nApples"
    func ok(_ text:String, prior:Bool = false, observed:Bool = true, empty:Bool = true,
            title:String = "Untitled — Edited") -> Bool {
        mayDiscardEditor(title:title,preexisting:prior,observed:observed,beganEmpty:empty,
                         content:text,expected:"oat milk",originalList:initial)
    }
    #expect(ok(final))
    #expect(!ok(final,prior:true))
    #expect(!ok(final,observed:false))
    #expect(!ok(final,empty:false))
    #expect(!ok(final,title:"Saved.rtf"))
    #expect(!ok("Bread\noat milk\nEggs\nOther"))
    #expect(!ok("oat milk"))
}

@Test @MainActor func dedicatedBrowserProfile() {
    let folder = URL(fileURLWithPath:"/group/temporary")
    let args = Browser.isolatedArguments(directory:folder)
    #expect(args.contains("--incognito"))
    #expect(args.contains("--user-data-dir=/group/temporary"))
    var windows = WindowHistory(prior:[50])
    #expect(windows.claim(id:50,observedNew:true) == false)
    #expect(windows.claim(id:51,observedNew:true) == true)
    #expect(windows.owned == [51])
}

@Test func inputAndDialogBoundaries() {
    #expect(quietInput([3,4,9]))
    #expect(!quietInput([4,0.25,6]))
    #expect(insideTaskWindow(front:2,hit:2,owner:"App",accessibilityOwner:nil))
    #expect(insideTaskWindow(front:2,hit:3,owner:"Panel",accessibilityOwner:2))
    #expect(!insideTaskWindow(front:2,hit:3,owner:"Panel",accessibilityOwner:4))
    #expect(checklistShape("Sunscreen\nHat\nTowel"))
    #expect(!checklistShape("Towel"))
}

@MainActor @Test func findIsolation() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original",forType:.string)
    let state = FindState(board:board)
    #expect(board.string(forType:.string) == nil)
    board.setString("test",forType:.string)
    state.restore()
    #expect(board.string(forType:.string) == "original")
}

@Test func heldOutWebChecks() throws {
    for (id, text, answer) in [(21,"Chicago $238","$238"),(22,"Honolulu 6:05 pm","6:05"),(24,"Boston $53","$53")] {
        let task = try #require(Spec.load().first { $0.id == id })
        #expect(Evidence.web(task,title:"",host:"",body:text,answer:answer).passed)
        #expect(!Evidence.web(task,title:"",host:"",body:text,answer:"unknown").passed)
    }
}

@Test @MainActor func permissionSheetOnlyDeclines() {
    #expect(Browser.declineButton("Don’t Allow"))
    #expect(!Browser.declineButton("Allow"))
    #expect(!Browser.declineButton("OK"))
}

@Test @MainActor func batchedPrivateTransitionRequiresANewVerifiedWindow() {
    #expect(Browser.newPrivateTarget(13, before:[10], verified:[10,13]))
    #expect(!Browser.newPrivateTarget(10, before:[10], verified:[10,13]))
    #expect(!Browser.newPrivateTarget(14, before:[10], verified:[10,13]))
}

@Test @MainActor func declineThenScrollIsAValidSequence() {
    let click = TandemInput.Command.click(x: 3, y: 4, button: .left, count: 1)
    let scroll = TandemInput.Command.scroll(x: 5, y: 6, dx: 0, dy: 40)
    #expect(Browser.dismissalFirst([click,scroll]))
    #expect(Browser.dismissalFirst([.wait(50),.key(["escape"]),scroll]))
    #expect(!Browser.dismissalFirst([scroll,click]))
    #expect(!Browser.dismissalFirst([click,.openApp("Other")]))
    #expect(!Browser.dismissalFirst([click,.type("unrelated")]))
    #expect(!Browser.dismissalFirst([.key(["return"])]))
}

@Test func manifestBrowserIsBinding() throws {
    for spec in try Spec.load() where spec.cleanup == "closePrivateWindow" {
        #expect(spec.acceptsBrowser(spec.bundle.isEmpty ? "org.other.browser" : spec.bundle))
        #expect(spec.acceptsBrowser("net.unrelated.browser") == spec.bundle.isEmpty)
        #expect(!spec.acceptsBrowser(nil))
    }
}

@Test func answerNeedsWholeObservedValue() throws {
    let tasks = try Spec.load()
    for (id, page, answer) in [(24,"Boston $530","$530 or $550"), (21,"Chicago $238.75","$238.75 and $238.70"),
                               (22,"Honolulu 16:05","16:05 or 18:05")] {
        let spec = try #require(tasks.first { $0.id == id })
        #expect(!Evidence.web(spec,title:"",host:"",body:page,answer:answer).passed)
    }
    #expect(overlaps("10 min, 30 min, 90 min", "10 min or 30 min", pattern: #"\b\d+ min"#))
    for (id, page, answer) in [(24,"Boston $530","$53"), (21,"Chicago $238.75","$238"),
                               (22,"Honolulu 16:05","6:05")] {
        let spec = try #require(tasks.first { $0.id == id })
        #expect(!Evidence.web(spec,title:"",host:"",body:page,answer:answer).passed)
    }
}
