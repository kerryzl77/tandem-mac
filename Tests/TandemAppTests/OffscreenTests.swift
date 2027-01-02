import AppKit
import Testing
@testable import TandemApp

#if DEBUG
// The window server's own list, so an override cannot answer for it.
@MainActor private func onScreen() -> [Int] {
    (NSWindow.windowNumbers(options:[.allSpaces]) ?? []).map(\.intValue)
}

@MainActor @Test func aTestNeverPutsAWindowOnScreen() throws {
    _ = NSApplication.shared
    #expect(!AppWindow.onScreen)
    let app = App(), bubble = app.controller.bubble
    let composer = try #require(bubble.views[1].window), ball = try #require(bubble.views[0].window)
    defer { bubble.views.forEach { $0.window?.orderOut(nil) }; bubble.endCountdown(); app.welcome.window.orderOut(nil) }
    // The ways the app shows something, each followed by what it believes and what is really there.
    let ways: [(String,() -> Void,() -> Bool)] = [
        ("composer",{ bubble.show(focus:true) },{ composer.isVisible }),
        ("typed result",{ bubble.render(.listening,"Text",active:true) },{ composer.isVisible }),
        ("dot",{ bubble.show(expanded:false) },{ ball.isVisible && !composer.isVisible }),
        ("card",{ _ = bubble.scratchpad(.add(id:"a",text:"Note",anchor:.automatic)) },{ bubble.views.count == 3 }),
        ("countdown",{ bubble.beginCountdown("Review",seconds:5,at:nil) },{ true }),
        ("setup",{ app.welcome.show() },{ app.welcome.window.isVisible }),
        ("ended",{ app.controller.update(.fail,nil) },{ composer.isVisible })]
    for (name,show,believes) in ways {
        show()
        #expect(believes(),"\(name)")
        #expect(onScreen().isEmpty,"\(name)")
        #expect(NSApp.keyWindow == nil && !NSApp.isActive,"\(name)")
    }
    // Each AppKit call that can show a window or give it the keyboard.
    let window = Panel(width:40,height:40)
    window.acceptsText = true
    for show in [{ window.orderFront(nil) },{ window.orderBack(nil) },{ window.orderFrontRegardless() },{ window.makeKey() },
                 { window.makeKeyAndOrderFront(nil) },{ window.order(.above,relativeTo:0) },{ window.setIsVisible(true) }] {
        show()
        #expect(onScreen().isEmpty && !window.isKeyWindow)
    }
    window.orderOut(nil)
    #expect(!window.isVisible)
}

// A window made any other way, in the app or in a test, would skip the guard above.
@Test func everyWindowIsAnAppWindow() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let calls = [#"class \w+: NS(Window|Panel)\b"#,#"NS(Window|Panel|Alert)\("#,#"NSApp\.activate\("#,#"NSStatusBar\."#,
                 "addChildWindow","beginSheet","deminiaturize","popUpContextMenu"]
    var found = Set<String>()
    let folders = ["Sources/TandemApp","Sources/TandemInput","Sources/TandemCapture","Sources/TandemSession","Sources/TandemCore",
                   "Sources/TandemLive","Sources/TandemMemory","Tests/TandemAppTests","Tests/TandemLiveTests","Tests/TandemInputTests",
                   "Tests/TandemMemoryTests","Tests/EvalTests"]
    for folder in folders.map(root.appendingPathComponent) {
        for name in try FileManager.default.contentsOfDirectory(atPath:folder.path)
        where name.hasSuffix(".swift") && name != "OffscreenTests.swift" {
            let source = try String(contentsOf:folder.appendingPathComponent(name),encoding:.utf8)
            for call in calls {
                if let match = source.range(of:call,options:.regularExpression) { found.insert(name + " " + source[match]) }
            }
        }
    }
    // The menu bar item and alerts belong to the running app's menu, which only its launch builds.
    #expect(found == ["AppWindow.swift class AppWindow: NSPanel","AppWindow.swift NSApp.activate(","Bubble.swift popUpContextMenu",
                      "main.swift NSAlert(","main.swift NSStatusBar."])
    // The real app turns its windows on before it makes the first one.
    let main = try String(contentsOf:root.appendingPathComponent("Sources/TandemApp/main.swift"),encoding:.utf8)
    let on = try #require(main.range(of:"\nAppWindow.onScreen = true\n")), made = try #require(main.range(of:"\nlet delegate = App()\n"))
    #expect(on.lowerBound < made.lowerBound)
}
#endif
