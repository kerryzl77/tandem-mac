import AppKit
import AVFoundation
import FixtureKit
import TandemLive

struct Options {
    static let usage = """
    swift run tandem-spike --preflight
    swift run tandem-spike --fixture-check --click
    swift run tandem-spike (--wav FILE | --mic) [--click] [--interrupt FILE]
        [--model gpt-live-1.2|gpt-realtime-2.1] [--fps 1...10]
    Shares only the fixture. --click can move the pointer up to twice.
    """
    var model = Model.live
    var wave: [Int16]?
    var interrupt: [Int16]?
    var mic = false, click = false
    var fps = 2
    init(_ args: [String]) throws {
        var it = args.makeIterator()
        while let arg = it.next() {
            switch arg {
            case "--click": click = true
            case "--mic": mic = true
            case "--wav", "--interrupt":
                guard let path = it.next() else { throw Failure(Self.usage) }
                let pcm = try WaveDevice.load(URL(fileURLWithPath: path))
                if arg == "--wav" { wave = pcm } else { interrupt = pcm }
            case "--model":
                guard let m = Model(rawValue: it.next() ?? "") else { throw Failure(Self.usage) }
                model = m
            case "--fps":
                guard let f = Int(it.next() ?? ""), (1...10).contains(f) else { throw Failure(Self.usage) }
                fps = f
            default: throw Failure(Self.usage)
            }
        }
        guard mic != (wave != nil), !mic || interrupt == nil else { throw Failure(Self.usage) }
    }
}

@main
struct Spike {
    static func preflight() throws {
        var missing = [String]()
        if !CGPreflightScreenCaptureAccess() { missing.append("Screen Recording") }
        if !AXIsProcessTrusted() { missing.append("Accessibility") }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != .authorized {
            missing.append("Microphone (\(mic == .notDetermined ? "not determined" : "denied or restricted"))")
        }
        if !missing.isEmpty { throw Failure("Missing permission: " + missing.joined(separator: ", ")) }
    }

    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] { print(Options.usage); return }
        do {
            if args == ["--preflight"] { try preflight(); print("Permissions OK"); return }
            if args == ["--fixture-check", "--click"] {
                try preflight()
                let fixture = Fixture()
                let log = try EventLog(url: URL(fileURLWithPath: "logs/check-\(UUID().uuidString).jsonl"), secret: "")
                let executor = try SpikeExecutor(fixture: fixture, log: log, enabled: true)
                let frame = Frame(id: "f_1", bounds: fixture.bounds, width: 1024, height: 640)
                let item: Object = ["type": "function_call", "call_id": "check", "name": "act",
                    "arguments": #"{"frame_id":"f_1","commands":[{"do":"click","x":512,"y":320}]}"#]
                let call = Call(["type": "response.output_item.done", "item": item])!
                Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(650))
                        executor.record(frame)
                        _ = try await executor.run(call, frame: frame, cancelled: false)
                        guard fixture.count == 1 else { throw Failure("Fixture click failed") }
                        exit(0)
                    } catch { fail(String(describing: error)) }
                }
                NSApplication.shared.run()
                return
            }
            let options = try Options(args)
            try preflight()
            guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty
            else { throw Failure("Missing OPENAI_API_KEY") }
            let url = URL(fileURLWithPath: "logs/\(options.model.rawValue)-\(UUID().uuidString).jsonl")
            let log = try EventLog(url: url, secret: key)
            print("Log \(url.lastPathComponent)")
            let trial = try Trial(options: options, log: log)
            // Independent cutoff also covers stalled WebRTC or AppKit callbacks.
            DispatchQueue.global().asyncAfter(deadline: .now() + 80) {
                FileHandle.standardError.write(Data("Session hard timeout (80s)\n".utf8))
                _exit(2)
            }
            Task { @MainActor in
                do {
                    try await trial.run(key: key)
                    exit(0)
                } catch {
                    let reason = log.safe(String(describing: error))
                    log.write("local", ["type": "failure", "reason": reason])
                    fail(reason)
                }
            }
            NSApplication.shared.run()
        } catch { fail(String(describing: error)) }
    }

    static func fail(_ text: String) -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        exit(1)
    }
}
