import TandemCapture
import AppKit
import FixtureKit
import TandemLive

@MainActor
final class Trial {
    let options: Options
    let log: EventLog
    let fixture = Fixture()
    let capture = Capture()
    let device: WaveDevice?
    let executor: SpikeExecutor
    var frame: Frame?
    var calls = Set<String>()
    var interrupted = false
    var ready = false
    var speechEnd: TimeInterval?
    var lastClick: TimeInterval?
    var finishAt: TimeInterval?
    var failure: Failure?
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(options: Options, log: EventLog) throws {
        self.options = options
        self.log = log
        device = options.mic ? nil : WaveDevice()
        executor = try SpikeExecutor(fixture: fixture, log: log, enabled: options.click)
        fixture.received = { [weak self] point, stamp, error in
            guard let self else { return }
            var row: Object = ["type": "fixture.click", "n": self.fixture.count, "x": point.x, "y": point.y,
                               "error_pt": error, "stamp": stamp]
            if let end = self.speechEnd ?? self.device?.speechEnd { row["from_end_s"] = stamp - end }
            if let last = self.lastClick { row["interval_s"] = stamp - last }
            self.lastClick = stamp
            self.log.write("local", row)
        }
    }

    func run(key: String) async throws {
        try await Task.sleep(for: .milliseconds(300))
        try await capture.start(windowID: fixture.id)
        defer { Task { try? await capture.stop() } }
        log.write("local", ["type": "setup", "scale": fixture.scale, "fps": options.fps,
                            "width": capture.width, "height": capture.height, "click": options.click,
                            "source": options.mic ? "mic" : "wav", "interrupt": options.interrupt != nil])
        let session = try Session(model: options.model, wave: device, log: log)
        defer { session.close() }
        try await session.connect(key: key)
        let timer = Task {
            do { try await self.pump(session) }
            catch { self.failure = Failure(String(describing: error)) }
            if !Task.isCancelled { session.close() }
        }
        defer { timer.cancel() }
        for await data in session.events {
            guard let event = try JSONSerialization.jsonObject(with: data) as? Object
            else { throw Failure("Invalid JSON event") }
            log.write("receive", event)
            if timer.isCancelled || timerFinished { break }
            try await handle(event, session: session)
        }
        if let failure { throw failure }
        guard timerFinished else { throw Failure("Channel closed before completion") }
    }

    var timerFinished = false
    func pump(_ session: Session) async throws {
        let start = now
        var nextVideo = start, nextStats = start + 2
        while now - start < 55 {
            try await Task.sleep(for: .milliseconds(20))
            if !ready && now - start > 10 { throw Failure("No session start event within 10 s") }
            guard ready else { continue }
            if now >= nextVideo && options.model == .live {
                let buffer = try capture.buffer()
                session.video(buffer)
                log.write("send", ["type": "video.frame", "bytes": CVPixelBufferGetDataSize(buffer)])
                nextVideo += 1.0 / Double(options.fps)
            }
            if now >= nextStats { await session.logStats(); nextStats = now + 2 }
            if speechEnd == nil, let stamp = device?.speechEnd {
                speechEnd = stamp
                log.write("local", ["type": "speech.end", "stamp": stamp])
            }
            if let finishAt, now >= finishAt {
                await session.logStats()
                timerFinished = true
                return
            }
        }
        await session.logStats()
        throw Failure("Trial timeout (55 s)")
    }

    func picture(_ session: Session, result: Object = [:], callID: String? = nil) throws {
        let current = Frame(id: "f_\(calls.count + 1)", bounds: fixture.bounds,
                            width: capture.width, height: capture.height)
        let jpeg = try capture.jpeg(crosshair: executor.lastClick)
        for event in try options.model.picture(current, jpeg: jpeg, result: result, callID: callID) {
            try session.send(event)
        }
        executor.record(current)
        frame = current
    }

    func handle(_ event: Object, session: Session) async throws {
        let type = event["type"] as? String
        let nested = event["event"] as? Object
        if let error = (event["error"] ?? nested?["error"]) as? Object {
            throw Failure(log.safe(String(describing: error)))
        }
        if type == (options.model == .live ? "session.started" : "session.created"), !ready {
            try picture(session)
            ready = true
            if let wave = options.wave {
                try await Task.sleep(for: .milliseconds(350))
                log.write("send", ["type": "audio.wav", "bytes": wave.count * 2])
                device?.enqueue(wave)
            }
            return
        }
        if type == "session.delegation.created", let pcm = options.interrupt, !interrupted {
            guard let end = device?.speechEnd else { throw Failure("Delegated before WAV ended") }
            speechEnd = end
            interrupted = true
            log.write("send", ["type": "interrupt.wav", "bytes": pcm.count * 2])
            device?.enqueue(pcm)
            finishAt = now + Double(pcm.count) / 48000 + 6
        }
        guard let call = Call(event), calls.insert(call.id).inserted, let frame else { return }
        guard calls.count <= 5 else { throw Failure("Tool-call limit reached") }
        let result = try await executor.run(call, frame: frame, cancelled: interrupted)
        try picture(session, result: result, callID: call.id)
        try session.send(["type": "response.create", "event_id": UUID().uuidString])
        if !interrupted && (executor.posted == 2 || (!options.click && call.name == "act")) && finishAt == nil {
            finishAt = now + 2
        }
    }
}
