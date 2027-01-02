import Foundation
import Testing

// Every place in the product that can refuse, hold or stop an action, with the owner's reason for it.
//   a  payment or deletion that the model declared: Yes or No
//   b  the user stopped this attempt or took over, or typed words that the model did not have yet
//   c  the act names no picture that Tandem recorded in this steering context, or the displays changed since
//   d  a macOS security or permission dialog, or a password field
//   e  it cannot run: malformed, outside the picture, no connection, nothing to post with
//   1  one press for one card
//   NONE  no reason of the owner's. The test fails until the place is gone or the owner decides.
// A new place, or one more of a known kind, fails too. Line numbers are found when the test runs.
private let inventory: [String:(count: Int,letter: String,what: String)] = [
    "Controller.swift|card|decision.resolve(false)":(6,"b","takeover, Stop or the end of the session"),
    "Controller.swift|hold|.milliseconds(500)":(1,"b","one press of Stop that arrives by two routes counts once"),
    "Controller.swift|card|decision.resolve(false,source:.button)":(1,"b","Stop"),
    "Controller.swift|card|decision.resolve(false,source:.escape)":(1,"b","Escape"),
    "Controls.swift|card|resolve(false)":(3,"b","cancelled, a Yes or No card without an answer, or a countdown that the Mac slept through (SPEC 2.3)"),
    "Bridge.swift|change|frame":(1,"c","the display changed or the picture is not on the list"),
    "Executor.swift|hold|frontmostApplication?.processIdentifier != target":(1,"e","only the test tools name a target app. The app passes none"),
    "Bridge.swift|result|invalid Invalid command batch":(1,"e","malformed"),
    "Bridge.swift|result|invalid":(1,"e","malformed"),
    "Bridge.swift|result|interrupted":(1,"b","the user acted"),
    "Bridge.swift|result|stale":(3,"c","an old picture, or an approval for another proposal"),
    "Bridge.swift|result|invalid A point lies outside the picture.":(1,"e","a point outside the picture"),
    "Bridge.swift|failure|stale":(2,"c","another display at the press"),
    "Bridge.swift|failure|unavailable macOS security approval belongs to the u":(1,"d","a security dialog at the press"),
    "Bridge.swift|failure|unavailable The Mac went to sleep before the press. ":(1,"b","the Mac slept after the answer. Sleep before the press ends that attempt (SPEC 2.3)"),
    "Bridge.swift|failure|unavailable The clipboard was busy. No text was inse":(1,"e","text with line breaks needs the clipboard"),
    "Bridge.swift|change|input":(2,"b","the user acted during the review"),
    "Bridge.swift|change|authority":(2,"d","macOS asks for the user's own hand"),
    "Executor.swift|failure|monitoring":(1,"d","no Input Monitoring permission, or a password field"),
    "Executor.swift|failure|tap":(1,"e","input can no longer be watched, so the user could not stop it"),
    "Executor.swift|failure|interrupted":(1,"b","the user acted"),
    "Executor.swift|failure|unavailable Paragraph breaks are not available in th":(1,"e","rehearsal only"),
    "Executor.swift|failure|stale":(4,"e","busy, or the clipboard or the pinned test app changed"),
    "Executor.swift|failure|protectedField":(2,"d","a password field"),
    "Executor.swift|failure|unavailable Executor is busy":(1,"e","another action is running"),
    "Executor.swift|failure|unavailable No workspace in tests":(1,"e","tests only"),
    "Executor.swift|failure|unavailable Expected an application name":(1,"e","malformed"),
    "InputTap.swift|failure|monitoring":(1,"d","no Input Monitoring permission"),
    "InputTap.swift|failure|tap":(1,"e","input cannot be watched"),
    "Launch.swift|failure|unavailable Several apps match this name.":(1,"e","no single app has that name"),
    "Launch.swift|failure|unavailable Application not found: \\(name)":(1,"e","no such app"),
    "Launch.swift|failure|unavailable \\(name) launch timeout: \\(last.descripti":(1,"e","the app did not start"),
    "LiveBrain.swift|call|reason":(1,"b","the user took over"),
    "LiveBrain.swift|failure|toolLimit":(1,"e","a command-line run only. It has nobody to press Stop"),
    "LiveBrain.swift|hold|chargeCall()":(2,"e","counts the calls. The row above is its only end"),
    "LiveBrain.swift|hold|onAnswer == nil, requestCalls >=":(1,"e","a command-line run only. In the app a request has no limit"),
    "LiveBrain.swift|failure|interrupted":(1,"b","the user acted"),
    "LiveBrain.swift|failure|requestTooLong":(1,"e","longer than the service takes"),
    "LiveBrain.swift|call|\"stop\",releasing:false":(2,"b","a call that the model's stop cancelled"),
    "LiveBrain.swift|call|\"typed\"":(2,"b","the user typed"),
    "LiveBrain.swift|call|pauseReason":(2,"b","the user took over"),
    "LiveBrain.swift|result|invalid":(1,"e","malformed"),
    "LiveBrain.swift|result|stale":(2,"c","no picture of this name in this steering context, or passes on how the card ended"),
    "LiveBrain.swift|result|skipped":(2,"b","the user's No or Stop, or a call that the model's stop cancelled"),
    "LiveBrain.swift|call|\"stale_response\"":(3,"b","a response that a newer one replaced"),
    "LiveBrain.swift|call|cutOff[current] ?? \"stale_response\"":(1,"b","a response that newer words or a takeover replaced"),
    "LiveBrain.swift|log|voice_reply_withheld":(1,"b","an answer for words that the user replaced"),
    "Loop.swift|failure|unavailable":(2,"e","no connection"),
    "Loop.swift|result|failed":(1,"e","rehearsal only"),
    "Loop.swift|failure|microphonePermission":(2,"d","no microphone permission"),
    "Loop.swift|failure|interrupted":(8,"b","the user acted"),
    "Loop.swift|failure|screenPermission":(1,"d","no Screen Recording permission"),
    "Loop.swift|change|authority":(1,"d","macOS security, or a malformed call"),
    "Loop.swift|log|timer_refused":(1,"d","the log line of the same place"),
    "Loop.swift|change|countdown":(1,"b","the card ended without an answer, as at a takeover"),
    "Loop.swift|change|input":(2,"b","the user acted"),
    "Loop.swift|failure|credential":(1,"e","no key"),
    "Loop.swift|result|invalid":(1,"e","harness only, a run limited to one region"),
]
private let patterns: [(String,String)] = [
    ("change",#"(?:refusal = |invalidated\(|frame\) \? )\.([a-z]\w+)"#),
    ("change",#"expected \? \.([a-z]\w+)"#),
    ("change",#"isCancelled \{ return \.([a-z]\w+)"#),
    ("failure",#"throw (?:InputFailure|SessionIssue)\.(\w+)(?:\("([^"]{0,40}))?"#),
    ("call",#"interrupt\((?:call\.)?id, ?reason: ?([^)]{1,60})\)"#),
    ("result",#"(?:BatchResult\(|all\()(?:Array\(repeating: ?|\[)?\.(stale|invalid|skipped|failed|interrupted)\b(?:[^\n]*?"([^"]{0,60}))?"#),
    ("card",#"(decision\.resolve\(false[^)]*\)|(?<!decision\.)\bresolve\(false[^)]*\)|unavailable = true)"#),
    ("log",#""type":"(\w*(?:held|refused|withheld|rejected|stalled)\w*)""#),
    ("hold",#"((?:progress|inputBudget)\.(?:refusal|refuseWait|permits)\b|(?<!func )\bchargeCall\(\)|(?<!func )\bendStalledRequest\b)"#),
    ("hold",#"((?:onAnswer == nil, )?requestCalls >=)"#),
    ("hold",#"< (\.milliseconds\(\d+\))"#),
    ("hold",#"(?:guard|if|!|&&|=)[^\n]*(shortcut\.reviewTab\(sendEarly\)|panel\.canShowCountdown)"#),
    ("hold",#"(epoch > 0) \|\|"#),
    ("hold",#"(frontmostApplication\?\.processIdentifier != target|front\(\) != expected)"#),
    ("hold",#"remaining == 0, self\?\.(\w+)"#),
]
// Not on the path of an action: starting a session, tests, rehearsal lists, what the user reads.
private let elsewhere = ["Rehearsal.swift","AppTest.swift","SessionNotice.swift","Prompt.swift","Capture.swift","Fixture.swift",
    "WaveDevice.swift","Session.swift","Confinement.swift","ProbeLaunch.swift","Welcome.swift","main.swift","RehearsalMeter.swift","Trial.swift"]
private let setup = ["Controller.swift|failure|","Controls.swift|failure|"]
private let harmless = ["LiveBrain.swift|log|create_held"]        // Waits for a running response to end.

private func places(_ sources: URL) throws -> [String:[String]] {
    var found = [String:[String]]()
    let files = FileManager.default.enumerator(at:sources,includingPropertiesForKeys:nil)?.compactMap { $0 as? URL } ?? []
    let expressions = try patterns.map { ($0.0,try NSRegularExpression(pattern:$0.1)) }
    for file in files where file.pathExtension == "swift" && !elsewhere.contains(file.lastPathComponent) {
        for (n,row) in try String(contentsOf:file,encoding:.utf8).components(separatedBy:"\n").enumerated() {
            let code = row.replacingOccurrences(of:#"\s//\s.*$"#,with:"",options:.regularExpression)
            for (kind,expression) in expressions {
                for match in expression.matches(in:code,range:NSRange(code.startIndex...,in:code)) {
                    let words = (1..<match.numberOfRanges).compactMap { Range(match.range(at:$0),in:code).map { String(code[$0]) } }.filter { !$0.isEmpty }
                    let key = [file.lastPathComponent,kind,words.joined(separator:" ")].joined(separator:"|")
                    if harmless.contains(key) || setup.contains(where:key.hasPrefix) { continue }
                    found[key,default:[]].append("\(n+1)")
                }
            }
        }
    }
    return found
}

@Test func everyRefusalHasAReasonOfTheOwners() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let found = try places(root.appendingPathComponent("Sources"))
    try #require(found.count > 20,"the scan found almost nothing")
    for (key,lines) in found.sorted(by:{ $0.key < $1.key }) {
        let at = lines.joined(separator:",")
        guard let known = inventory[key] else { Issue.record("UNKNOWN \(key) at line \(at)"); continue }
        #expect(lines.count <= known.count,"MORE \(key): \(lines.count) places, \(known.count) known, lines \(at)")
        #expect(known.letter != "NONE","NONE \(key) at line \(at): \(known.what)")
    }
}

// The scan itself sees a refusal of a new kind or in a new place.
@Test(arguments:["throw InputFailure.unavailable(\"This looks risky\")","outcome = .invalidated(.recipient)","return BatchResult([.skipped],note:\"Ask the user\")",
    "return all(.stale, \"The label changed\")","decision.resolve(false,source:.doubt)","log.write(\"local\",[\"type\":\"send_withheld\"])",
    "guard clock.now - due < .milliseconds(80) else { return }","try interrupt(call.id,reason:\"unsure\")"])
func theScanSeesANewRefusal(line: String) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    try ("func f() {\n    " + line + "\n}\n").write(to:folder.appendingPathComponent("Loop.swift"),atomically:true,encoding:.utf8)
    let found = try places(folder)
    #expect(found.keys.contains { inventory[$0] == nil },"\(found)")
}
