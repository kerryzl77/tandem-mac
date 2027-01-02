import Foundation
import TandemLive
import TandemCore

struct Spec: Decodable {
    let id: Int
    let request: String
    let seconds: Int
    let apps: [String]
    let bundle: String
    let verifier: String
    let expected: String
    let cleanup: String
    let row: Int?
    let wav: Bool?

    // A named browser is part of the task. Open-ended web tasks retain
    // the runner's normal private-window and ownership checks.
    func acceptsBrowser(_ identifier: String?) -> Bool {
        guard let identifier, !identifier.isEmpty else { return false }
        return bundle.isEmpty || bundle == identifier
    }

    var date: Date { Calendar.current.date(byAdding: .day, value: 14, to: Date())! }
    var text: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US")
        format.dateFormat = "MMMM d, yyyy"
        return request.replacingOccurrences(of: "{twoWeeks}", with: format.string(from: date))
    }

    static func load() throws -> [Spec] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "evals/tasks.json"))
        return try JSONDecoder().decode([Self].self, from: data)
    }
}

struct Meter {
    var start: Double?
    var end: Double?
    var request: Double?
    var answer: Double?
    var calls = 0
    var creates = 0
    private var delegations = 0
    private var awaitingDelegation = false
    private var recordedRequest = false
    private var terminals = 0
    var records = 0
    var tokens = 0.0
    var clicks: [ClickTarget] = []
    var commands: [Act] = []
    var seenApps: Set<String> = []
    mutating func observe(_ direction: String, _ event: Object, now: Double) {
        switch event["type"] as? String {
        case "POST": start = now
        case "request":
            request = now
            if event["source"] as? String == "wav" { recordedRequest = true }
        case "response.create":
            creates += 1
            awaitingDelegation = true
        case "session.input_transcript.delta":
            awaitingDelegation = false
        case "session.delegation.created":
            // A typed turn also generates a delegation before its one response.
            if !awaitingDelegation { delegations += 1 }
            awaitingDelegation = false
        case "response.completed", "response.failed", "response.incomplete", "response.cancelled":
            awaitingDelegation = false
            terminals += 1
            guard let usage = event["usage"] as? Object, let input = usage["input_tokens"] as? Int,
                  let output = usage["output_tokens"] as? Int else { return }
            records += 1
            let detail = usage["input_tokens_details"] as? Object
            let cached = Double(detail?["cached_tokens"] as? Int ?? 0)
            let written = Double(detail?["cache_write_tokens"] as? Int ?? 0)
            tokens += (Double(input + output * 5) - cached * 0.95 + written * 0.25) / 1e6
        case "response.output_item.done":
            if let call = Call(event), call.name == "act" {
                calls += 1
                if let act = try? JSONDecoder().decode(Act.self, from: Data(call.arguments.utf8)) { commands.append(act) }
            }
        case "result":
            if let name = event["front_app"] as? String { seenApps.insert(name) }
            if let click = event["click"] as? Object,
               let data = try? JSONSerialization.data(withJSONObject: click),
               let target = try? JSONDecoder().decode(ClickTarget.self, from: data) { clicks.append(target) }
        case "answer" where direction == "local", "stop": answer = now
        case "end": end = now
        default: break
        }
    }
    var seconds: Double { max(0, (answer ?? end ?? 0) - (request ?? start ?? 0)) }
    var duration: Double { max(0, (end ?? 0) - (start ?? end ?? 0)) }
    var missing: Int {
        // Older recordings predate delegation logging. Count that first turn once.
        let expected = creates + max(delegations, recordedRequest ? 1 : 0)
        return max(terminals, expected) - records
    }
    var usd: Double {
        duration * 0.07 / 60 + tokens + Double(missing) * (records == 0 ? 0.01 : tokens / Double(records))
    }
}

@MainActor final class Receipt: SessionLog {
    let file: EventLog
    var meter = Meter()
    var observeResult: (() -> Void)?
    init(_ url: URL, key: String) throws { file = try EventLog(url: url, secret: key) }
    func safe(_ text: String) -> String { file.safe(text) }
    func write(_ direction: String, _ event: Object) {
        file.write(direction, event)
        meter.observe(direction, event, now: ProcessInfo.processInfo.systemUptime)
        if event["type"] as? String == "result" { observeResult?() }
    }
}

#if DEBUG
@MainActor public final class AppMeter: SessionLog {
    private let receipt: Receipt
    public init(_ url: URL, key: String) throws { receipt = try Receipt(url,key:key) }
    public func safe(_ text: String) -> String { receipt.safe(text) }
    public func write(_ direction: String, _ event: Object) { receipt.write(direction,event) }
    public var seconds: Double { receipt.meter.seconds }
    public var usd: Double { receipt.meter.usd }
}
#endif
