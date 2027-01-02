import Foundation
import Testing
@testable import TandemLive

private let frame = Frame(id: "f_1", bounds: CGRect(x: -512, y: 20, width: 512, height: 320),
                          width: 1024, height: 640)

@Test func sessionConfig() throws {
    let data = try JSONSerialization.data(withJSONObject: Model.live.offer("offer"))
    let body = try #require(JSONSerialization.jsonObject(with: data) as? Object)
    #expect(body["transport"] as? [String: String] == ["type": "webrtc", "sdp": "offer"])
    let config = try #require(body["session"] as? Object)
    #expect(config["model"] as? String == "gpt-live-1.2")
    #expect(config["store"] as? Bool == false)
    let delegation = try #require(config["delegation"] as? Object)
    #expect(delegation["type"] as? String == "responses")
    let backend = try #require(delegation["responses"] as? Object)
    #expect(backend["model"] as? String == "gpt-6.1-terra")
    #expect(backend["parallel_tool_calls"] as? Bool == false)
    let tools = try #require(backend["tools"] as? [Object])
    #expect(tools.compactMap { $0["name"] as? String } == ["act", "look", "stop"])
    let stop = try #require(tools.first { $0["name"] as? String == "stop" })
    // It says what the call ends and what goes on. The request itself stays open.
    for part in ["Ends input on the Mac that has not finished","closes an open card","The request stays open"] {
        #expect((stop["description"] as? String)?.contains(part) == true)
    }
    #expect((Model.realtime.config["tools"] as? [Object])?.count == 2)
    let parameters = try #require(tools[0]["parameters"] as? Object)
    let properties = try #require(parameters["properties"] as? Object)
    #expect((properties["commands"] as? Object)?["maxItems"] as? Int == 3)
    #expect(Model.realtime.config["delegation"] == nil)
}

@Test func multilineBatchToolContract() throws {
    for model in [Model.live, .realtime] {
        let act = try #require(model.tools.first { $0["name"] as? String == "act" })
        let description = try #require(act["description"] as? String)
        #expect(!description.contains("only waits") && !description.contains("line break"))
        #expect(description.contains("typing, key presses and clicks"))
    }
}

@Test func retinaAndOffsetMapping() {
    #expect(frame.point(x: 512, y: 320) == CGPoint(x: -256, y: 180))
    #expect(frame.point(x: 1023, y: 639) == CGPoint(x: -0.5, y: 339.5))
    #expect(frame.point(x: 0, y: 0) == frame.bounds.origin)
    #expect(frame.point(x: 1024, y: 0) == nil)
    #expect(frame.point(x: -1, y: 1) == nil)
    #expect(frame.point(x: 0, y: 640) == nil)
    let scaled = Frame(id: "f", bounds: CGRect(x: 20, y: -100, width: 600, height: 200), width: 900, height: 800)
    #expect(scaled.point(x: 150, y: 200) == CGPoint(x: 120, y: -50))
}

// Synthetic protocol samples. Keep live captures in a separate replay test.
@Test func completedEventsOnly() throws {
    let raw = #"{"type":"response.event","delegation_id":"d","event":{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c","name":"act","status":"completed","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":512,\"y\":320}]}"}}}"#
    let event = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object)
    let call = try #require(Call(event))
    #expect(call.id == "c")
    #expect(call.action?.singleClick(in: frame) == CGPoint(x: -256, y: 180))
    var direct = try #require(event["event"] as? Object)
    #expect(Call(direct)?.name == "act")
    var item = try #require(direct["item"] as? Object)
    item["status"] = "incomplete"
    direct["item"] = item
    #expect(Call(direct) == nil)
    item["status"] = "completed"
    direct["item"] = item
    direct["type"] = "response.function_call_arguments.delta"
    #expect(Call(direct) == nil)
}

@Test func refusesUnsafeActions() throws {
    for commands in [#"{"do":"type"}"#, #"{"do":"click","x":0,"y":0,"button":"right"}"#,
                     #"{"do":"click","x":0,"y":0,"count":2}"#,
                     #"{"do":"click","x":0,"y":0},{"do":"click","x":1,"y":1}"#] {
        let raw = #"{"frame_id":"f_1","commands":[\#(commands)]}"#
        let action = try JSONDecoder().decode(Action.self, from: Data(raw.utf8))
        #expect(action.singleClick(in: frame) == nil)
    }
    let data = Data(#"{"frame_id":"old","commands":[{"do":"click","x":1,"y":1}]}"#.utf8)
    #expect(try JSONDecoder().decode(Action.self, from: data).singleClick(in: frame) == nil)
}

@Test @MainActor func imageResultsAndRedaction() throws {
    let bytes = Data([1, 2, 3, 4])
    let live = try Model.live.picture(frame, jpeg: bytes, callID: "c")
    #expect(live.count == 1)
    let item = try #require(live[0]["item"] as? Object)
    #expect(item["type"] as? String == "function_call_output")
    let content = try #require(item["output"] as? [[String: String]])
    #expect(content[0]["text"]?.contains(frame.id) == true)
    #expect(content[1]["image_url"]?.hasSuffix(bytes.base64EncodedString()) == true)
    let realtime = try Model.realtime.picture(frame, jpeg: bytes, callID: "c")
    #expect(realtime.count == 2)
    #expect((realtime[0]["item"] as? Object)?["output"] is String)
    let scrubbed = EventLog.scrub(live + realtime)
    let text = String(decoding: try JSONSerialization.data(withJSONObject: scrubbed), as: UTF8.self)
    #expect(!text.contains(bytes.base64EncodedString()))
    #expect(text.contains("\"bytes\":4"))
    let audio = EventLog.scrub(["type": "response.output_audio.delta", "delta": bytes.base64EncodedString()])
    #expect((audio as? Object)?["delta"] as? [String: Int] == ["bytes": 4])
}

// Captured Live trial, with opaque service identifiers shortened.
@Test func replayLiveTwoStepClick() throws {
    let records = [
        #"{"event_id":"e1","type":"response.event","event":{"output_index":0,"sequence_number":28,"type":"response.output_item.done","item":{"call_id":"c1","status":"completed","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"x\":512,\"y\":320}]}","id":"i1","name":"act","type":"function_call"}},"delegation_id":"d"}"#,
        #"{"event_id":"e2","type":"response.event","event":{"output_index":0,"type":"response.output_item.done","sequence_number":28,"item":{"id":"i2","arguments":"{\"frame_id\":\"f_2\",\"commands\":[{\"do\":\"click\",\"x\":512,\"y\":320}]}","type":"function_call","name":"act","status":"completed","call_id":"c2"}},"delegation_id":"d"}"#,
    ]
    for (index, raw) in records.enumerated() {
        let envelope = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object)
        let call = try #require(Call(envelope))
        let captured = Frame(id: "f_\(index + 1)", bounds: CGRect(x: 24, y: 348, width: 512, height: 320),
                             width: 1024, height: 640)
        #expect(call.id == "c\(index + 1)")
        #expect(call.action?.singleClick(in: captured) == CGPoint(x: 280, y: 508))
    }
}

// The first call omitted x and y, then the
// service retried against the updated frame. IDs shortened for replay.
@Test func replayRealtimeMissingCoordinatesAndRetry() throws {
    let raw = [
        #"{"response_id":"r1","type":"response.output_item.done","output_index":1,"event_id":"e1","item":{"call_id":"c1","name":"act","arguments":"{\"frame_id\":\"f_1\",\"commands\":[{\"do\":\"click\",\"button\":\"left\"}]}","type":"function_call","id":"i1","status":"completed"}}"#,
        #"{"output_index":1,"type":"response.output_item.done","item":{"type":"function_call","call_id":"c2","arguments":"{\"frame_id\":\"f_2\",\"commands\":[{\"do\":\"click\",\"button\":\"left\",\"x\":512,\"y\":320}]}","name":"act","id":"i2","status":"completed"},"event_id":"e2","response_id":"r2"}"#,
    ]
    let actions = try raw.map { record in
        let event = try #require(JSONSerialization.jsonObject(with: Data(record.utf8)) as? Object)
        return try #require(Call(event)?.action)
    }
    #expect(actions[0].singleClick(in: frame) == nil)
    let next = Frame(id: "f_2", bounds: frame.bounds, width: frame.width, height: frame.height)
    #expect(actions[1].singleClick(in: next) == CGPoint(x: -256, y: 180))
}

@Test func requiredCoordinates() throws {
    let tools = try #require(Model.realtime.config["tools"] as? [Object])
    let parameters = try #require(tools.first?["parameters"] as? Object)
    let fields = try #require(parameters["properties"] as? Object)
    let items = try #require((fields["commands"] as? Object)?["items"] as? Object)
    let variants = try #require(items["anyOf"] as? [Object])
    #expect(variants.count == 6)
    for variant in variants {
        let props = try #require(variant["properties"] as? Object)
        let name = try #require(((props["do"] as? Object)?["enum"] as? [String])?.first)
        let keys = try #require(variant["required"] as? [String])
        let positional = ["click", "scroll"].contains(name)
        #expect(keys.contains("x") == positional)
        #expect(keys.contains("y") == positional)
    }
}
