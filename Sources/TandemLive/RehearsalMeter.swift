#if DEBUG
import Foundation
import TandemCore

/// Rehearsal only. One connection per process, and a stop on estimated cost, time and missing usage.
/// It can only refuse. It counts what the service reports at fixed rates and does not know the invoice.
@MainActor package final class RehearsalMeter {
    package enum Stop: String, Error, CustomStringConvertible {
        case connection = "second-connection", cost = "cost-limit", context = "long-context", time = "time-limit"
        case usage = "usage-missing", file = "file-not-written", over = "already-over"
        package var description: String { "Rehearsal ended: " + rawValue + ". Nothing was sent." }
    }
    package struct Totals: Equatable, Sendable {
        package var prior = 0.0, spent = 0.0, reserved = 0.0, minutes = 0.0
        package var connections = 0, requests = 0, input = 0, output = 0
        package var total: Double { prior + spent + reserved }
        package var row: Object {
            ["prior_usd":prior,"spent_usd":spent,"reserved_usd":reserved,"total_usd":total,"minutes":minutes,
             "connections":connections,"requests":requests,"input_tokens":input,"output_tokens":output]
        }
    }
    // Billionths of a dollar, so sums are exact. Cached input counts at the full rate.
    private static let minute = 70_000_000, inputToken = 1_250, outputToken = 5_000
    /// Above this many input tokens the service charges other rates for the whole request. Those rates
    /// are not recorded here, so a request that could pass it is refused.
    package static let longContext = 272_000
    /// The next context can hold more than Tandem sent. The largest growth between two reports in 8,708
    /// logged responses was 91,395 tokens.
    package static let growth = 100_000
    package static let longest = Duration.seconds(900), usageWait = Duration.seconds(60)
    /// A person speaks more slowly than a script and is not hurried.
    package static let longestVoice = Duration.seconds(1800)
    /// Dollars unless the list names another amount, and the most it may name.
    package static let usual = 3.5, most = 10.0
    // Connection time still to come while the session closes. Also covers the time between two file writes.
    private static let closing = Duration.seconds(30), rewrite = Duration.seconds(5)

    private struct Open { var id: String?, since: ContinuousClock.Instant }
    private let clock: any SessionClock, launched: ContinuousClock.Instant, prior: Int, reserve: Int, limit: Int
    /// The list asks for the microphone.
    package let voice: Bool
    private let save: (Totals) throws -> Void
    private var connected: ContinuousClock.Instant?, written: ContinuousClock.Instant?
    private var open = [Open](), reported = Set<String>(), tokens = 0, totals = Totals()
    private var history = BackendHistory(), context = 0, counted = 0
    package private(set) var stopped: Stop?
    /// Called once, after everything here already refuses.
    package var onStop: ((Stop) -> Void)?
    /// The list check that must hold before anything paid goes out.
    package var allowed: () throws -> Void = {}

    /// Nil unless `prior` is from 0 to `limit`, and `limit` is above 0 and at most `most`.
    /// With `voice` the run may last longer, and an answer the user talked over that never reports its
    /// usage stays charged in full instead of ending the run.
    package init?(prior: Double, limit: Double = RehearsalMeter.usual, voice: Bool = false, outputLimit: Int = ModelSettings().maxOutputTokens, clock: any SessionClock = SystemSessionClock(),
                  save: @escaping (Totals) throws -> Void) {
        guard prior.isFinite, limit.isFinite, limit > 0, limit <= Self.most, prior >= 0, prior <= limit else { return nil }
        self.limit = Int((limit * 1e9).rounded(.down))
        self.voice = voice
        self.prior = Int((prior * 1e9).rounded(.up))
        // The input size of a request is not known in advance, so every request holds back the largest one allowed.
        reserve = Self.longContext * Self.inputToken + outputLimit * Self.outputToken
        self.clock = clock
        self.save = save
        launched = clock.now
    }

    private func time(_ span: Duration) -> Int { Int((span / .seconds(60) * Double(Self.minute)).rounded(.up)) }
    private func spent(_ extra: Duration) -> Int { tokens + (connected.map { time(clock.now - $0 + extra) } ?? 0) }
    private func total(_ more: Int = 0) -> Int { prior + spent(Self.closing) + (open.count + more) * reserve }

    /// While running, includes the time to close, so a crash cannot leave too low a total.
    package func current(closed: Bool = false) -> Totals {
        var now = totals
        now.prior = Double(prior) / 1e9
        now.spent = Double(spent(closed ? .zero : Self.closing)) / 1e9
        now.reserved = Double(open.count * reserve) / 1e9
        now.minutes = connected.map { (clock.now - $0) / .seconds(60) } ?? 0
        return now
    }
    private func write() throws {
        do { try save(current()); written = clock.now } catch { throw stop(.file) }
    }
    @discardableResult private func stop(_ reason: Stop) -> Stop {
        if stopped == nil { stopped = reason; onStop?(reason) }
        return reason
    }
    /// For an end that came from somewhere else. Nothing paid goes out after it.
    package func halt() { if stopped == nil { stopped = .over } }

    /// Before the connection request is written. Without room for one response it is not worth opening.
    package func connect() throws {
        if let stopped { throw stopped }
        guard connected == nil else { throw stop(.connection) }
        try allowed()
        guard clock.now - launched < (voice ? Self.longestVoice : Self.longest) else { throw stop(.time) }
        guard total(1) + time(Self.closing) <= limit else { throw stop(.cost) }
        connected = clock.now          // Billed from the attempt, even if it fails.
        totals.connections = 1
        try write()
    }
    /// Before a response request is written.
    package func request() throws {
        try tick()
        try allowed()
        guard context + (history.bytes - counted) + Self.growth <= Self.longContext else { throw stop(.context) }
        guard total(1) <= limit else { throw stop(.cost) }
        open.append(Open(id:nil,since:clock.now))
        totals.requests += 1
        try write()
    }
    /// Text that will be part of the next context.
    package func sending(_ event: Object) { history.record(event) }

    /// Often. Ends the run once a limit has passed, without waiting for another request.
    package func tick() throws {
        if let stopped { throw stopped }
        guard clock.now - launched < (voice ? Self.longestVoice : Self.longest) else { throw stop(.time) }
        guard voice || open.allSatisfy({ clock.now - $0.since < Self.usageWait }) else { throw stop(.usage) }
        guard total() <= limit else { throw stop(.cost) }
        if connected != nil, written.map({ clock.now - $0 >= Self.rewrite }) ?? true { try write() }
    }

    private static let terminal: Set<String> = ["response.completed","response.failed","response.incomplete","response.cancelled"]
    /// Every event the service sends, before anything else reads it.
    package func observe(_ data: Data) {
        guard let outer = try? JSONSerialization.jsonObject(with:data) as? Object else { return }
        let event = outer["type"] as? String == "response.event" ? outer["event"] as? Object ?? outer : outer
        guard let type = event["type"] as? String else { return }
        let response = event["response"] as? Object
        let id = type == "session.delegation.created" ? (event["delegation"] as? Object)?["response_id"] as? String
                                                      : response?["id"] as? String ?? event["response_id"] as? String
        if ["session.delegation.created","response.created","response.in_progress"].contains(type) {
            guard let id, !reported.contains(id), !open.contains(where:{ $0.id == id }) else { return }
            if let n = open.firstIndex(where:{ $0.id == nil }) { open[n].id = id; return }
            // The service started this one by itself. It cannot be held back, so it is counted and can end the run.
            open.append(Open(id:id,since:clock.now))
        } else if Self.terminal.contains(type) {
            if let id, reported.contains(id) { return }
            // Cut off without usage: its whole reservation stays charged and the wait ends the run.
            guard let usage = response?["usage"] as? Object, let input = Self.count(usage["input_tokens"]),
                  let output = Self.count(usage["output_tokens"]) else { return }
            if let id { reported.insert(id) }
            if let n = open.firstIndex(where:{ $0.id == id }) ?? open.firstIndex(where:{ $0.id == nil }) ?? (id == nil ? open.indices.first : nil) {
                open.remove(at:n)
            }
            totals.input += input
            totals.output += output
            tokens += input * Self.inputToken + output * Self.outputToken
            context = input + output
            counted = history.bytes
            // It went over in spite of the allowance. The cost is unknown, so no later run may count on any money left.
            if input > Self.longContext { tokens = max(tokens,limit); stop(.context) }
        } else { return }
        if stopped == nil, total() > limit { stop(.cost) }
        try? write()
    }
    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let whole = Int(exactly:number.doubleValue), (0...100_000_000).contains(whole) else { return nil }
        return whole
    }
}

/// Stands between the brain and its connection, so no path can reach the service around the meter.
@MainActor package final class MeteredTransport: Brain {
    private let inner: any Brain, meter: RehearsalMeter
    package let events: AsyncStream<Data>
    package var legacyActions: Bool { inner.legacyActions }
    package var link: TransportLink { inner.link }
    package init(_ inner: any Brain, meter: RehearsalMeter) {
        self.inner = inner
        self.meter = meter
        let (stream, out) = AsyncStream<Data>.makeStream(), source = inner.events
        events = stream
        Task { @MainActor in
            for await data in source { meter.observe(data); out.yield(data) }
            out.finish()
        }
    }
    package func connect(key: String) async throws {
        try meter.connect()
        try await inner.connect(key:key)
    }
    package func send(_ event: Object) throws {
        if let stopped = meter.stopped { throw stopped }
        if event["type"] as? String == "response.create" { try meter.request() }
        try inner.send(event)
        meter.sending(event)
    }
    package func close() { inner.close() }
}
#endif
