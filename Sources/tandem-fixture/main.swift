import AppKit
import FixtureKit

let checking = CommandLine.arguments.contains("--check")
let messaging = CommandLine.arguments.contains("--message")
let fixture = Fixture(expanded: !checking && !messaging, messaging: messaging)
fixture.routeProcessClicks()
if CommandLine.arguments.contains("--check") {
    Task { @MainActor in
        try await Task.sleep(for: .milliseconds(650))
        exit(fixture.ownsButton(at: CGPoint(x: fixture.bounds.midX, y: fixture.bounds.midY)) ? 0 : 1)
    }
}
NSApplication.shared.run()
