import Foundation
import TandemInput

public struct Act: Decodable, Sendable {
    // The proposal states its expected effect. Only the host selects a review.
    package enum Effect: String, Decodable, CaseIterable, Sendable {
        case local = "none", external, payment, deletion, security, unknown
        package var claim: String {
            switch self {
            case .local: "Local edit or navigation"
            case .external: "External action"
            case .payment: "Payment"
            case .deletion: "Deletion"
            case .security: "Security approval"
            case .unknown: "Uncertain effect"
            }
        }
    }
    package let effect: Effect?

    // One mutually exclusive review classification. Older callers used
    // needs_confirmation for every submission, even routine messages.
    package enum ReviewMode: String, Sendable { case routine_send, countdown, explicit, unclassified, invalid }
    // What the model says it sends. It fills in the card where this Mac cannot read the screen.
    package struct SendIntent: Sendable, Equatable {
        package enum Kind: String, Decodable, Sendable, CaseIterable { case message, assistant, attachment, edit }
        package let kind: Kind
        package let recipient: String
        package let body: String?
    }
    package let send: SendIntent?
    package let review: ReviewMode?
    public let frame_id: String
    public let commands: [Command?]
    // The model classifies a request. The host binds the review to one
    // activation, regardless of the app or how it exposes its editor.
    // Decide whether a submission was proposed independently of whether
    // the command list is eligible for a single review. A malformed batch
    // must never silently become a group of reversible commands.
    package var declaresSubmission: Bool {
        if let send {
            guard send.kind != .edit else { return false }
            return commands.contains {
                switch $0 {
                case .click, .key: true
                default: false
                }
            }
        }
        return review == .routine_send
    }
    package var isOrdinarySubmission: Bool {
        declaresSubmission && isSingleActivation && review != .explicit && review != .invalid && review != .countdown
    }
    package var isSingleActivation: Bool {
        guard !commands.isEmpty, commands.dropFirst().allSatisfy({
            if case .wait = $0 { return true }
            return false
        }) else { return false }
        switch commands[0] {
        case .click(_,_,.left,1): return true
        case .key(let keys): return declaresSubmission || review == .countdown || review == .explicit || keys.last == "return" || keys == ["space"]
        default: return false
        }
    }

    func isSame(as other: Act) -> Bool {
        commands == other.commands && review == other.review && effect == other.effect && send == other.send
    }

    package var multipleClicks: Bool {
        commands.filter { if case .click = $0 { return true }; return false }.count > 1
    }

    public init(frameID: String, commands: [Command?]) {
        self.effect = nil
        self.send = nil
        self.review = nil
        self.frame_id = frameID
        self.commands = commands
    }

    private enum Field: CodingKey { case frame_id, commands, effect, review, send, routine_send, needs_confirmation }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Field.self)
        effect = try? c.decode(Effect.self,forKey:.effect)
        let tagged = !c.contains(.effect) && (try? c.decode(String.self,forKey:.review)) == "routine_send"
        send = try? SendIntent(from:c.superDecoder(forKey:.send),tagged:tagged)
        if c.contains(.send), !((try? c.decodeNil(forKey:.send)) ?? false), send == nil {
            review = .invalid
        } else if c.contains(.effect) {
            if c.contains(.review) || c.contains(.routine_send) || c.contains(.needs_confirmation) {
                review = .invalid
            } else {
                switch effect {
                case .local where send == nil || send?.kind == .edit: review = nil
                case .local, .external, .unknown: review = send == nil ? .countdown : .routine_send
                case .payment, .deletion: review = .explicit
                case .security, nil: review = .invalid
                }
            }
        } else if c.contains(.review) {
            // A mixed or malformed request conveys no authority. It cannot
            // fall back to an explicit payment/deletion or a timed send.
            switch try? c.decode(String.self,forKey:.review) {
            case _ where c.contains(.needs_confirmation) || c.contains(.routine_send): review = .invalid
            case "routine_send": review = .routine_send
            case "countdown": review = .countdown
            case "explicit": review = .explicit
            default: review = .invalid
            }
        } else if c.contains(.routine_send) {
            let asked = (try? c.decode(Bool.self,forKey:.needs_confirmation)) == true
            review = (try? c.decode(Bool.self,forKey:.routine_send)) == true ? .routine_send : (asked ? .unclassified : nil)
        } else {
            review = (try? c.decode(Bool.self,forKey:.needs_confirmation)) == true ? .unclassified : nil
        }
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
    public static let stopped = Self(status: "interrupted", code: "stop")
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
    /// What the card of this action showed. A value of its own, since it can hold typed text.
    public var card_showed: String?
    /// The index of the command that was the press of its card, for this Mac's own record. It ran if its row says so
    /// and was cut off otherwise. Nil: no press, also if a click used the card up and the Return behind it stayed out.
    package var press: Int?
    /// Commands that had run before the card opened behind open_app. The card decided on the rest.
    package var ranBefore = 0
    public var front_app: String?
    public var click: ClickTarget?
    public var frame_id: String?
    public var screenshot: Data?

    private enum CodingKeys: String, CodingKey {
        case results, posted_characters, note, card_showed, front_app, click, frame_id, screenshot
    }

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
    // Process identity is only for local replay protection.
    var ownerPID: pid_t?
    private enum CodingKeys: String, CodingKey { case app, window, role, label, windowID }
    public init(app: String, window: String, role: String, label: String, windowID: Int) {
        self.app = app
        self.window = window
        self.role = role
        self.label = label
        self.windowID = windowID
    }
}

extension Act.SendIntent {
    private enum Field: CodingKey { case kind, recipient, body }

    package init(from decoder: Decoder, tagged:Bool = false) throws {
        let c = try decoder.container(keyedBy: Field.self)
        // Earlier kinds such as repeat, answer and clarify are ordinary messages.
        let name = tagged && !c.contains(.kind) ? nil : try c.decode(String.self,forKey:.kind)
        kind = name.flatMap(Kind.init) ?? .message
        recipient = try c.decodeIfPresent(String.self,forKey:.recipient) ?? ""
        body = try c.decodeIfPresent(String.self,forKey:.body)
    }
}
