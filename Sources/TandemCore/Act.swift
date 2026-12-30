import Foundation
import TandemInput

public struct Act: Decodable, Sendable {
    package static let returnRule = "Only waits may follow the return key or typed text containing a line break. Send later commands in a separate act using the new frame."

    // One mutually exclusive review classification. Older callers used
    // needs_confirmation for every submission, even routine messages.
    package enum ReviewMode: String, Sendable { case routine_send, explicit, unclassified }
    // Terra describes what the current user requested. The session checks
    // the evidence against the current input and the executor's readback.
    package struct SendIntent: Decodable, Sendable {
        package enum Kind: String, Decodable, Sendable, CaseIterable {
            case message, assistant, answer, repeatSend = "repeat", attachment, edit, clarify
        }
        package enum Authority: String, Decodable, Sendable, CaseIterable { case ordinary, conflict, consequential, unclear }
        package let authority: Authority
        package let kind: Kind
        package let recipient: String
        package let window_only: Bool
        package let action: String?
        package let body: String?
        package let skip_wait: String?
    }
    package let send: SendIntent?
    package let review: ReviewMode?
    package let reviewSeconds: Int?
    public let frame_id: String
    public let commands: [Command?]
    // A review can bind only to a draft that already exists. Ignore a
    // trailing wait, but never let a type + submit pair skip the readback.
    package var combinesDraftAndSubmit: Bool {
        var typed = false
        for command in commands {
            switch command {
            case .type: typed = true
            case .key(let keys) where keys.last == "return" && typed: return true
            case .click where typed: return true
            default: continue
            }
        }
        return false
    }

    package var multipleClicks: Bool {
        commands.filter { if case .click = $0 { return true }; return false }.count > 1
    }

    public init(frameID: String, commands: [Command?]) {
        self.send = nil
        self.review = nil
        self.reviewSeconds = nil
        self.frame_id = frameID
        self.commands = commands
    }

    private enum Field: CodingKey { case frame_id, commands, review, review_seconds, send, routine_send, needs_confirmation }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Field.self)
        if c.contains(.review) {
            let kind = try? c.decode(String.self, forKey:.review)
            review = kind == "routine_send" && !c.contains(.needs_confirmation) && !c.contains(.routine_send)
                ? .routine_send : .explicit
        } else if c.contains(.routine_send) {
            let asked = (try? c.decode(Bool.self,forKey:.needs_confirmation)) == true
            review = (try? c.decode(Bool.self,forKey:.routine_send)) == true ? .routine_send : (asked ? .explicit : nil)
        } else {
            review = (try? c.decode(Bool.self,forKey:.needs_confirmation)) == true ? .unclassified : nil
        }
        send = try? c.decode(SendIntent.self,forKey:.send)
        let duration = try? c.decode(Int.self,forKey:.review_seconds)
        reviewSeconds = review == .routine_send ? duration : nil
        frame_id = (try? c.decode(String.self, forKey: .frame_id)) ?? ""
        var list = try c.nestedUnkeyedContainer(forKey: .commands)
        var parsed: [Command?] = []
        while !list.isAtEnd {
            let element = try list.superDecoder()
            parsed.append(try? Self.parse(element))
        }
        commands = parsed
    }

    private enum Arg: CodingKey { case `do`, x, y, button, count, dx, dy, text, chord, name, ms }
    private static func parse(_ decoder: Decoder) throws -> Command? {
        let c = try decoder.container(keyedBy: Arg.self)
        func number(_ key: Arg, default fallback: Int? = nil) throws -> Int {
            if let fallback, !c.contains(key) { return fallback }
            return try c.decode(Int.self, forKey: key)
        }
        switch try c.decode(String.self, forKey: .do) {
        case "click":
            let name = c.contains(.button) ? try c.decode(String.self, forKey: .button) : "left"
            guard let button = MouseButton(rawValue: name) else { return nil }
            return try .click(x: number(.x), y: number(.y), button: button, count: number(.count, default: 1))
        case "scroll":
            return try .scroll(x: number(.x), y: number(.y), dx: number(.dx, default: 0), dy: number(.dy))
        case "type": return try .type(c.decode(String.self, forKey: .text))
        case "key": return try Keys.parseCombo(c.decode(String.self, forKey: .chord)).map(Command.key)
        case "open_app": return try .openApp(c.decode(String.self, forKey: .name))
        case "wait": return try .wait(number(.ms))
        default: return nil
        }
    }
}

public struct CommandResult: Encodable, Equatable, Sendable {
    public let status: String
    public let code: String?
    public static let ok = Self(status: "succeeded", code: nil)
    public static let invalid = Self(status: "failed", code: "invalid_command")
    public static let failed = Self(status: "failed", code: "execution_failed")
    public static let stale = Self(status: "skipped", code: "stale_context")
    public static let interrupted = Self(status: "interrupted", code: "user_input")
    public static let skipped = Self(status: "skipped", code: nil)
    public static let confirm = Self(status: "needs_confirmation", code: nil)
}

/// What a look saw while it watched for a change. A timeout proves nothing.
public struct ScreenChange: Equatable, Sendable {
    public enum Outcome: String, Sendable { case changed, timeout, changing, cancelled }
    public let outcome: Outcome
    public let changeMs: Int?   // To the first different sample, from the call or a fresh baseline.
    public let totalMs: Int
    public let prior: Bool      // Compared with an earlier screenshot, not a fresh baseline.
    public var settled: Bool { outcome == .changed || outcome == .timeout }
    public init(_ outcome: Outcome, changeMs: Int? = nil, totalMs: Int, prior: Bool = false) {
        self.outcome = outcome
        self.changeMs = changeMs
        self.totalMs = totalMs
        self.prior = prior
    }
}

public struct BatchResult: Encodable, Sendable {
    public var results: [CommandResult]
    public var posted_characters: Int?
    public var note: String?
    public var front_app: String?
    public var click: ClickTarget?
    public var frame_id: String?
    public var screenshot: Data?

    public init(_ results: [CommandResult], note: String? = nil) {
        self.results = results
        self.note = note
    }
}

public struct ClickTarget: Codable, Sendable, Equatable {
    public let app: String
    public let window: String
    public let role: String
    public let label: String
    public let windowID: Int
    public init(app: String, window: String, role: String, label: String, windowID: Int) {
        self.app = app
        self.window = window
        self.role = role
        self.label = label
        self.windowID = windowID
    }
}
