import AppKit
import FixtureKit
import TandemCore
import TandemInput
import TandemLive

/// Keep the spike's two-click, fixture-only authorization independent of the
/// capabilities of the shared executor.
@MainActor
final class SpikeExecutor {
    let fixture: Fixture
    let log: EventLog
    private let bridge: ToolBridge?
    private(set) var lastClick: CGPoint?
    private(set) var posted = 0

    init(fixture: Fixture, log: EventLog, enabled: Bool) throws {
        self.fixture = fixture
        self.log = log
        if enabled {
            let input = try TandemInput.Executor(target: getpid())
            fixture.routeProcessClicks()
            bridge = ToolBridge(executor: input, sendLike: { _ in false }) { event in
                guard let x = event.x, let y = event.y, fixture.ownsButton(at: CGPoint(x: x, y: y))
                else { throw Failure("Refused click outside visible fixture button") }
            }
        } else {
            bridge = nil
        }
    }

    func record(_ frame: Frame) {
        let area = DisplayGeometry(id: CGMainDisplayID(), x: frame.bounds.minX, y: frame.bounds.minY,
            widthPt: frame.bounds.width, heightPt: frame.bounds.height, scale: fixture.scale)
        bridge?.record(id: frame.id, mapping: Mapping(shotW: frame.width, shotH: frame.height, display: area))
    }

    func run(_ call: Call, frame: Frame, cancelled: Bool) async throws -> Object {
        lastClick = nil
        if call.name == "look" { return [:] }
        guard call.name == "act", let act = try? JSONDecoder().decode(Act.self, from: Data(call.arguments.utf8))
        else { return ["results": [["status": "failed", "code": "invalid_command"]]] }
        func encode(_ result: BatchResult) throws -> Object {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? Object ?? [:]
        }
        func refuse(_ status: CommandResult) throws -> Object {
            try encode(BatchResult(Array(repeating: status, count: act.commands.count)))
        }
        if cancelled { return try refuse(.interrupted) }
        guard let bridge else { return try refuse(.failed) }
        guard act.commands.count == 1, case .click(let x, let y, .left, 1) = act.commands[0], posted < 2
        else { return try refuse(.invalid) }
        guard frame.bounds == fixture.bounds, frame.id == act.frame_id else { return try refuse(.stale) }
        let before = fixture.count
        let result = await bridge.run(act)
        guard result.results == [.ok] else { return try encode(result) }
        posted += 1
        log.write("local", ["type": "pointer.posted", "frame_id": frame.id, "x": x, "y": y])
        for _ in 0..<50 where fixture.count == before { try await Task.sleep(for: .milliseconds(10)) }
        guard fixture.count == before + 1 else { throw Failure("Fixture did not confirm exactly one click") }
        try await Task.sleep(for: .milliseconds(100))
        lastClick = CGPoint(x: x, y: y)
        return try encode(result)
    }
}
