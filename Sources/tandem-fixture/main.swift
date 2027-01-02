import AppKit
import FixtureKit

let checking = CommandLine.arguments.contains("--check")
let messaging = CommandLine.arguments.contains("--message")
let fixture = Fixture(expanded: !checking && !messaging, messaging: messaging)
fixture.routeProcessClicks()
// Cmd+A and Cmd+V reach a text view through the Edit menu.
let edit = NSMenu(title: "Edit"), bar = NSMenu()
edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
bar.addItem(NSMenuItem())
bar.addItem(NSMenuItem())
bar.items[1].submenu = edit
NSApplication.shared.mainMenu = bar
if CommandLine.arguments.contains("--check") {
    Task { @MainActor in
        try await Task.sleep(for: .milliseconds(650))
        exit(fixture.ownsButton(at: CGPoint(x: fixture.bounds.midX, y: fixture.bounds.midY)) ? 0 : 1)
    }
}
NSApplication.shared.run()
