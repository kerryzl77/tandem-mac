import Foundation
import Testing
import TandemCore
import TandemLive

// Use the same Brain defaults as Session. Only the event stream and the
// endpoints for screen capture and input are local to this test.
@MainActor private final class EffectPeer: Brain, SessionLog {
    let (events, stream) = AsyncStream<Data>.makeStream()
    var outputs = [Object]()
    func connect(key: String) async throws { Issue.record("Unexpected connection") }
    func close() { stream.finish() }
    func write(_ direction: String, _ event: Object) {}
    func safe(_ text: String) -> String { text }
    func emit(_ event: Object) throws { stream.yield(try JSONSerialization.data(withJSONObject:event)) }
    func send(_ event: Object) throws {
        if let item = event["item"] as? Object, item["type"] as? String == "function_call_output" {
            outputs.append(item)
        }
    }
}

@MainActor @Test(arguments:["missing", "oldReview", "mixedReview", "mixedRoutine", "mixedConfirmation",
                            "null", "unknown", "misspelled", "local", "split", "next"])
func defaultTransportRequiresSingleEffect(_ packet: String) async throws {
    let peer = EffectPeer()
    var frames = 0, executions = 0, reviews = 0
    var frameID = ""
    let parts = packet == "split" ? ["sam","ple"] : [packet == "next" ? "NEXT" : "sample"]
    let valid = ["local","split","next"].contains(packet)
    let brain = LiveBrain(transport:peer,log:peer,capture:{
        frames += 1
        frameID = FrameRecord.name(frames)
        let frame = Frame(id:frameID,bounds:CGRect(x:0,y:0,width:80,height:80),width:80,height:80)
        return (frame,Data([0]),frames)
    },execute:{ act, approved in
        executions += 1
        #expect(!approved)
        #expect(act.commands == parts.map { .type($0) })
        return BatchResult(Array(repeating:.ok,count:act.commands.count))
    },confirm:{ _ in reviews += 1; return false })
    defer { brain.close() }
    try peer.emit(["type":"session.started"])
    do {
        _ = try await brain.run {
            try await brain.submit("Type " + parts.joined())
            let commands = parts.map { ["do":"type","text":$0] }
            var args: Object = ["frame_id":frameID,"commands":commands]
            if packet != "missing" && packet != "oldReview" { args["effect"] = "none" }
            switch packet {
            case "oldReview", "mixedReview": args["review"] = "countdown"
            case "mixedRoutine": args["routine_send"] = false
            case "mixedConfirmation": args["needs_confirmation"] = false
            case "null": args["effect"] = NSNull()
            case "unknown": args["effect"] = "unknown"
            case "misspelled": args["effect"] = "outside"
            default: break
            }
            let raw = String(decoding:try JSONSerialization.data(withJSONObject:args),as:UTF8.self)
            try peer.emit(["type":"response.created","response":["id":"r"]])
            try peer.emit(["type":"response.output_item.done","response_id":"r",
                           "item":["type":"function_call","name":"act","call_id":"c","arguments":raw]])
            try peer.emit(["type":"response.completed","response":["id":"r"]])
            peer.close()
        }
    } catch where String(describing:error) == LiveBrain.closedMessage {
        // End of the finite event stream. Require the correlated result below.
    }
    // An effect the model declares unknown gets the ordinary card, which this user declines. A malformed packet gets none.
    let card = packet == "unknown"
    #expect(reviews == (card ? 1 : 0))
    #expect(executions == (valid ? 1 : 0))
    try #require(peer.outputs.count == 1)
    #expect(peer.outputs[0]["call_id"] as? String == "c")
    let content = try #require(peer.outputs[0]["output"] as? [Object])
    let text = try #require(content.first?["text"] as? String)
    let decoded = try JSONSerialization.jsonObject(with:Data(text.utf8))
    let payload = try #require(decoded as? Object)
    let results = try #require(payload["results"] as? [Object])
    #expect(results.count == parts.count)
    for result in results {
        #expect(result["status"] as? String == (valid ? "succeeded" : card ? "skipped" : "failed"))
        if !valid && !card { #expect(result["code"] as? String == "invalid_command") }
    }
}
