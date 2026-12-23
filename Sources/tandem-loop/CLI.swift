import AppKit
import TandemSession
import TandemInput
import TandemLive

struct Options {
    static let usage = "tandem-loop (--text REQUEST | --wav FILE | --mic) [--max-seconds 1...300] [--deny-risky] [--log-dir DIR]"
    var seconds = 90
    var deny = false
    var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Tandem/sessions")
    var request: Request?
    var trial: String?

    init(_ args: [String]) throws {
        var it = args.makeIterator()
        func value() throws -> String {
            guard let arg = it.next(), !arg.isEmpty else { throw Failure(Self.usage) }
            return arg
        }
        while let flag = it.next() {
            switch flag {
            case "--text" where request == nil: request = .text(try value())
            case "--wav" where request == nil: request = .wav(try WaveDevice.load(URL(fileURLWithPath: value())))
            case "--mic" where request == nil: request = .mic
            case "--deny-risky": deny = true
            case "--log-dir": directory = URL(fileURLWithPath: try value(), isDirectory: true)
            case "--max-seconds":
                guard let n = Int(try value()), (1...300).contains(n) else { throw Failure(Self.usage) }
                seconds = n
            case "--trial": trial = try value()
            default: throw Failure(Self.usage)
            }
        }
        guard request != nil, trial == nil || deny else { throw Failure(Self.usage) }
    }
}

@main struct CLI {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] { print(Options.usage); return }
        do {
            if args == ["--preflight"] {
                try Loop.preflight(mic: true)
                print("Permissions OK")
                return
            }
            let options = try Options(args)
            let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? ""
            let url = options.directory.appendingPathComponent(UUID().uuidString + ".jsonl")
            let log = try EventLog(url: url, secret: key)
            print("Log \(url.lastPathComponent)")
            _ = NSApplication.shared
            let trial: Trial?
            do { trial = try options.trial.map { try Trial($0, log: log) } }
            catch {
                log.write("local", ["type": "failure", "reason": log.safe(String(describing: error))])
                throw error
            }
            let input = try TandemInput.Executor(target: trial?.pid, newApplicationInstance: trial?.isolated == true || trial?.mode == "notes")
            trial?.executor = input
            let loop = Loop(executor: input, log: log, boundary: trial)
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(min(options.seconds <= 90 ? 89 : 300, options.seconds + 3))) {
                FileHandle.standardError.write(Data("Session hard timeout\n".utf8))
                _exit(2)
            }
            Task { @MainActor in
                var code: Int32 = 0
                do {
                    let result = try await loop.start(options.request!, key: key, seconds: options.seconds,
                                                      denyRisky: options.deny) { pending in
                        FileHandle.standardError.write(Data("needs_confirmation \(pending)\nAllow? [y/N] ".utf8))
                        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                        while poll(&fd, 1, 0) == 0 {
                            if input.stopReason != nil { return false }
                            try? await Task.sleep(for: .milliseconds(30))
                        }
                        return readLine() == "y"
                    }
                    print(result)
                    if input.stopReason != nil && result != "REFUSED" { code = 2 }
                } catch {
                    let reason = log.safe(String(describing: error))
                    log.write("local", ["type": "failure", "reason": reason])
                    print(reason)
                    code = 1
                }
                do { try await trial?.finish() }
                catch {
                    let reason = log.safe(String(describing: error))
                    log.write("local", ["type": "trial_failure", "reason": reason])
                    print(reason)
                    code = 1
                }
                exit(code)
            }
            NSApplication.shared.run()
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }
}
