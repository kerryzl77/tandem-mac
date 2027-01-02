import Foundation
import CoreGraphics
import TandemCore

public struct Failure: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public struct Frame: Equatable, Sendable {
    public let id: String
    public let bounds: CGRect
    public let width: Int
    public let height: Int
    public let note: String?       // A fact about the picture itself.

    public init(id: String, bounds: CGRect, width: Int, height: Int, note: String? = nil) {
        self.note = note
        self.id = id
        self.bounds = bounds
        self.width = width
        self.height = height
    }

    // Both the screenshot and Quartz have their origin at the top left.
    public func point(x: Int, y: Int) -> CGPoint? {
        guard (0..<width).contains(x), (0..<height).contains(y), !bounds.isEmpty else { return nil }
        return CGPoint(x: bounds.minX + CGFloat(x) * bounds.width / CGFloat(width),
                       y: bounds.minY + CGFloat(y) * bounds.height / CGFloat(height))
    }
}

public struct Action: Decodable {
    public struct Command: Decodable {
        public let `do`: String
        public let x, y, count: Int?
        public let button: String?
    }
    public let frame_id: String
    public let commands: [Command]

    public func singleClick(in frame: Frame) -> CGPoint? {
        guard frame_id == frame.id, commands.count == 1, let cmd = commands.first,
              cmd.do == "click", cmd.button ?? "left" == "left", cmd.count ?? 1 == 1,
              let x = cmd.x, let y = cmd.y else { return nil }
        return frame.point(x: x, y: y)
    }
}

public typealias Object = [String: Any]

public struct Call {
    public let id, name, arguments: String

    public init?(_ envelope: Object) {
        let event = envelope["type"] as? String == "response.event" ? envelope["event"] as? Object : envelope
        guard event?["type"] as? String == "response.output_item.done",
              let item = event?["item"] as? Object, item["type"] as? String == "function_call",
              item["status"] == nil || item["status"] as? String == "completed",
              let id = item["call_id"] as? String, !id.isEmpty,
              let name = item["name"] as? String, let arguments = item["arguments"] as? String else { return nil }
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public var action: Action? {
        guard name == "act" else { return nil }
        return try? JSONDecoder().decode(Action.self, from: Data(arguments.utf8))
    }
}

public struct ModelSettings: @unchecked Sendable {
    public var extraTools: [Object] = []   // Tools the app answers itself, such as the task list.
    public enum Effort: String, Sendable { case low, medium, high }
    public var effort: Effort
    public var maxOutputTokens: Int
    public var observeChange = false   // Experiment. Lets look wait for a screen change.
    public var memory = false          // Off unless the user turned long-term memory on.
    public var memoryBriefing: String? // Saved notes for the start of this session.

    public init(effort: Effort = .medium, maxOutputTokens: Int = 4096) {
        self.effort = effort
        self.maxOutputTokens = maxOutputTokens
    }
}

public enum Model: String, Sendable {
    case live = "gpt-live-1.2"
    case realtime = "gpt-realtime-2.1"

    var tools: [Object] { tools(.init()) }
    private func tools(_ settings: ModelSettings) -> [Object] {
        func variant(_ name: String, _ description: String, required: [String], optional: [String] = []) -> Object {
            var fields: Object = ["do": ["type": "string", "enum": [name]] as Object]
            for key in required + optional {
                switch key {
                case "button": fields[key] = ["type": "string", "enum": ["left", "right"]] as Object
                case "name", "text", "chord": fields[key] = ["type": "string"]
                case "count": fields[key] = ["type": "integer", "enum": [1, 2]] as Object
                case "ms": fields[key] = ["type": "integer", "minimum": 0, "maximum": 5000] as Object
                default: fields[key] = ["type": "integer"]
                }
            }
            return ["type": "object", "description": description, "required": ["do"] + required, "properties": fields,
                    "additionalProperties": false]
        }
        let variants = [
            variant("click", "Click at x,y in pixels from the top left of the screenshot named by frame_id. button is left (default) or right. count is 1 (default) or 2 for a double click. The result identifies the element hit when available.",
                    required: ["x", "y"], optional: ["button", "count"]),
            variant("scroll", "Scroll at screenshot x,y by dy and optional dx (default 0). Positive dy scrolls down. One unit is a nominal pixel, converted to wheel lines at 40 units per line, rounded with a minimum of one line for nonzero movement.",
                    required: ["x", "y", "dy"], optional: ["dx"]),
            variant("type", "Insert text literally into the focused field.", required: ["text"]),
            variant("key", "Press one chord. Modifiers and key are joined with +, e.g. cmd+r, cmd+minus, shift+left, return, escape. Modifiers are cmd, shift, option, control, fn and rightcmd, rightshift, rightoption, rightcontrol. Keys are letters, digits, punctuation or the named keys return, tab, space, delete (backspace), forwarddelete, escape, home, end, pageup, pagedown, left, right, up, down, help, capslock, f1 through f12, volumeup, volumedown, mute, minus, plus, equal, comma, period, slash, backslash, semicolon, quote, backtick.",
                    required: ["chord"]),
            variant("open_app", "Open or activate an application by name.", required: ["name"]),
            variant("wait", "Pause for ms milliseconds, from 0 to 5000.", required: ["ms"]),
        ]
        let commands: Object = [
            "type": "array", "minItems": 1, "maxItems": 3, "items": ["anyOf": variants],
        ]
        let send: Object = [
            "type":"object", "required":["kind"], "additionalProperties":false,
            "description":"Details of a draft or submission. The card shows them.",
            "properties":[
                "kind":["type":"string","enum":Act.SendIntent.Kind.allCases.map(\.rawValue),
                        "description":"What it is: edit for a draft, assistant for an assistant prompt, attachment for a file, message for any other send."] as Object,
                "recipient":["type":"string","description":"Intended person, conversation or assistant."],
                "body":["type":"string","description":"The message text, for the card."]
            ] as Object
        ]
        let parameters: Object = [
            "type": "object", "required": ["frame_id", "commands", "effect"],
            "properties": ["frame_id": ["type": "string"], "commands": commands, "send":send,
                           "effect": ["type":"string", "enum":Act.Effect.allCases.map(\.rawValue), "description":"\(Prompt.declares) external is any other outward effect, such as a message, post, file, document sharing or a permission the user asked you to give a website, which needs no send: the app shows a card with a 5-second countdown and then runs it. none is navigation, focus or a draft. security is signing in, entering a password, answering a macOS security or permission dialog, or giving a website a permission the user did not ask for. These belong to the user. unknown is an effect none of these describes. The app acts on this value and does not detect payments or deletions itself."] as Object,
                           "status": ["type":"string", "description":"Short present action shown to the user, such as Checking the export. Up to 58 characters."]],
        ]
        var tools: [Object] = [
            ["type": "function", "name": "act", "parameters": parameters,
             "description": "Runs 1 to 3 commands in order on the screenshot named by frame_id. One act can hold up to 3 single left clicks on visible buttons in the same window, or typing, key presses and clicks on controls that are already visible. A double click is an act of its own. Put any preparation before the send, payment or deletion and end the act with that single action. The result has the status of each command, a fresh screenshot with frame_id, and screen_changing, which reports observed motion or an unconfirmed stable frame. Unrelated animation can continue."],
            ["type": "function", "name": "look", "description": "Returns a fresh numbered screenshot. One already comes with each typed request and action result.",
             "parameters": ["type": "object", "properties": Object()] as Object],
        ]
        if self == .live && settings.observeChange {
            tools[1]["description"] = "Returns a fresh numbered screenshot. With change_ms, look returns a new screenshot once the screen differs from before and has settled, and never watches longer than change_ms. A flash that goes back is ignored. change in the result is changed (a different screen settled), timeout (no change), changing (the screen was not seen to settle in time) or cancelled (stopped early). wait pauses for a set length."
            tools[1]["parameters"] = ["type": "object", "properties": [
                "change_ms": ["type": "integer", "minimum": 0, "maximum": 5000] as Object] as Object] as Object
        }
        if self == .live && settings.memory {
            func tool(_ name: String, _ description: String, _ field: String, _ about: String) -> Object {
                ["type":"function", "name":name, "description":description,
                 "parameters":["type":"object", "required":[field], "additionalProperties":false,
                               "properties":[field:["type":"string", "description":about] as Object] as Object] as Object]
            }
            tools.append(["type":"function", "name":"remember",
                "description":"Saves one short fact for later sessions, such as something the user asks to keep or a lasting preference they told you. Passwords, keys, and card or ID numbers are refused.",
                "parameters":["type":"object", "required":["text"], "additionalProperties":false,
                              "properties":["text":["type":"string", "description":"One sentence, under 500 characters."] as Object,
                                            "asked":["type":"boolean", "description":"True when the user asked you to remember this. False or absent when you chose to save it."] as Object] as Object] as Object])
            tools.append(["type":"function", "name":"recall",
                "description":"Searches saved notes, and with history also summaries of earlier tasks. They describe past sessions.",
                "parameters":["type":"object", "required":["query"], "additionalProperties":false,
                              "properties":["query":["type":"string", "description":"Keywords. Every word has to occur. Empty returns recent entries."] as Object,
                                            "history":["type":"boolean", "description":"True to include tasks, also an ongoing one. Defaults to false."] as Object] as Object] as Object])
            tools.append(tool("forget", "Deletes one saved note or task summary.", "id", "The id from recall."))
            tools.append(["type":"function", "name":"revise", "description":"Edits one saved note.",
                "parameters":["type":"object", "required":["id","text"], "additionalProperties":false,
                              "properties":["id":["type":"string", "description":"The id from recall."] as Object,
                                            "text":["type":"string", "description":"The new sentence, under 500 characters."] as Object] as Object] as Object])
        }
        if self == .live { tools += settings.extraTools }
        if self == .live {
            tools.append(["type":"function", "name":"stop",
                "description":"Ends input on the Mac that has not finished: closes an open card, stops the running commands, discards queued calls and releases held keys. The result lists each call with how many commands ran and how many did not. The request stays open, and later calls in the same response run.",
                "parameters":["type":"object", "properties":Object(), "additionalProperties":false] as Object])
            for i in tools.indices { tools[i]["strict"] = false }
        }
        return tools
    }

    public var config: Object { configuration(.init()) }

    public func configuration(_ settings: ModelSettings) -> Object {
        let instructions = Prompt.desktop
        switch self {
        case .live:
            let backend: Object = [
                "model": "gpt-6.1-terra", "reasoning": ["effort": settings.effort.rawValue], "max_output_tokens": settings.maxOutputTokens,
                "parallel_tool_calls": false, "instructions": instructions, "tools": tools(settings),
            ]
            return [
                "model": rawValue, "store": false, "speech_eagerness": "medium",
                "instructions": "Each spoken desktop request goes to the desktop assistant in full, and so does each interruption. Replies are brief.",
                "delegation": ["type": "responses", "responses": backend] as Object,
            ]
        case .realtime:
            return ["type": "realtime", "model": rawValue, "instructions": instructions,
                    "tools": tools, "max_output_tokens": settings.maxOutputTokens, "reasoning": ["effort": settings.effort.rawValue]]
        }
    }

    public func offer(_ sdp: String) -> Object {
        ["session": config, "transport": ["type": "webrtc", "sdp": sdp]]
    }

    private func create(_ item: Object) -> Object {
        ["type": self == .live ? "response.item.create" : "conversation.item.create",
         "event_id": UUID().uuidString, "item": item]
    }

    public func picture(_ frame: Frame, jpeg: Data, result: Object = [:], callID: String? = nil) throws -> [Object] {
        var payload = result
        payload["frame_id"] = frame.id
        payload["width"] = frame.width
        payload["height"] = frame.height
        let label = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let content = [
            ["type": "input_text", "text": label],
            ["type": "input_image", "detail": self == .live ? "original" : "high",
             "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString()],
        ]
        let image = create(["type": "message", "role": "user", "content": content])
        guard let callID else { return [image] }
        var output: Object = ["type": "function_call_output", "call_id": callID]
        if self == .live {
            output["output"] = content
            return [create(output)]
        }
        output["output"] = label
        return [create(output), image]
    }
}
