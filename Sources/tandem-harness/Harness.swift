import AppKit
import ScreenCaptureKit
import TandemCore
import TandemInput

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func jsonLine<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try JSONEncoder().encode(value) + Data([10]))
}

@main
struct Harness {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] {
            print("swift run tandem-harness <file.json>  # posts real input. First frame f_1, display pixels.")
            return
        }
        // Keep keyboard focus on the foreground app.
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                if args == ["--preflight"] {
                    let executor = try TandemInput.Executor()
                    try executor.check(executor.generation)
                    print("Accessibility, posting and Input Monitoring OK. Input tap enabled.")
                } else if args.count == 3, args[0] == "--executor-tests", let pid = pid_t(args[1]) {
                    try await FixtureTests(pid: pid, log: URL(fileURLWithPath: args[2])).run()
                } else if args.count == 1 {
                    try await run(URL(fileURLWithPath: args[0]))
                } else { throw CheckFailure("Expected a JSON file") }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FAILED: \(error)\n".utf8))
                exit(1)
            }
        }
        NSApplication.shared.run()
    }

    @MainActor static func run(_ url: URL) async throws {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let calls: [Act]
        if let one = try? decoder.decode(Act.self, from: data) { calls = [one] }
        else { calls = try decoder.decode([Act].self, from: data) }
        let input = try TandemInput.Executor()
        let bridge = ToolBridge(executor: input)
        // Every call in the file has already arrived. Input during a capture
        // must also invalidate subsequent preloaded actions.
        let ticket = input.generation
        guard CGPreflightScreenCaptureAccess() else { throw CheckFailure("Missing Screen Recording permission") }
        _ = try await capture("f_1", bridge: bridge)
        for (index, call) in calls.enumerated() {
            var result = await bridge.run(call, ticket: ticket)
            let id = "f_\(index + 2)"
            try await Task.sleep(for: .milliseconds(75))
            result.screenshot = try await capture(id, bridge: bridge)
            result.frame_id = id
            try jsonLine(result)
            if let reason = input.stopReason { throw CheckFailure(reason) }
            if result.results.contains(.interrupted) || result.results.contains(.failed) ||
                result.results.contains(.confirm) { break }
        }
    }

    @MainActor static func capture(_ id: String, bridge: ToolBridge) async throws -> Data {
        let layout = Displays.all()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let window = content.windows.first { $0.owningApplication?.processID == front && $0.windowLayer == 0 }
        let d = window.flatMap { Displays.containing(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) } ?? Displays.main
        guard let display = content.displays.first(where: { $0.displayID == d.id })
        else { throw CheckFailure("Cannot locate front display") }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(d.widthPt * d.scale)
        config.height = Int(d.heightPt * d.scale)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let mapping = Mapping(shotW: image.width, shotH: image.height, display: d)
        var marked = image
        if let point = bridge.lastClick, let pixel = mapping.toShot(point.x, point.y),
           let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let x = CGFloat(pixel.x), y = CGFloat(image.height - pixel.y)
            canvas.setStrokeColor(NSColor.systemRed.cgColor)
            canvas.setLineWidth(3)
            canvas.strokeLineSegments(between: [
                CGPoint(x: x - 15, y: y), CGPoint(x: x + 15, y: y),
                CGPoint(x: x, y: y - 15), CGPoint(x: x, y: y + 15),
            ])
            marked = canvas.makeImage() ?? image
        }
        guard let jpeg = NSBitmapImageRep(cgImage: marked).representation(using: .jpeg, properties: [.compressionFactor: 0.75])
        else { throw CheckFailure("Screenshot encoding failed") }
        bridge.record(FrameRecord(id: id, mapping: mapping,
                                  layout: layout, front: front))
        return jpeg
    }
}
