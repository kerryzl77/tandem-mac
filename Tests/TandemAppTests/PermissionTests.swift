import AppKit
import AVFoundation
import Testing
@testable import TandemApp

@MainActor private func click(_ welcome: Welcome, _ label: String) throws {
    let views = try #require(welcome.window.contentView).subviews
    let buttons = views.flatMap(\.subviews).compactMap { $0 as? NSButton }
    let button = try #require(buttons.first { ($0.accessibilityLabel() ?? $0.title) == label })
    #expect(button.sendAction(button.action,to:button.target))
}

@MainActor private func statuses(_ welcome: Welcome, _ text: String) -> Int {
    let labels = welcome.window.contentView?.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }
    return labels?.filter { $0.stringValue == text }.count ?? 0
}

@MainActor private func returnToWelcome(_ welcome: Welcome) {
    welcome.windowDidResignKey(Notification(name:NSWindow.didResignKeyNotification,object:welcome.window))
    welcome.refreshForFocus()
    welcome.refreshForFocus() // Duplicate focus delivery must reuse the snapshot.
}

@Test @MainActor func settingsDoNotRequestDesktopAccess() throws {
    _ = NSApplication.shared
    var panes: [String] = []
    var checks = 0
    // Recreating setup used to rearm both prompt requests after every update.
    for _ in 0..<8 {
        let welcome = Welcome(credentials:AppCredentials(contains:{false}),checkDesktop:{
            checks += 1
            return (false,.needsTrust)
        })
        welcome.openSettings = { panes.append($0.absoluteString) }
        welcome.requestMic = { _ in Issue.record("Unexpected microphone request") }
        welcome.micStatus = { .authorized }
        welcome.refreshForFocus()
        #expect(statuses(welcome,"Needs access") == 2)
        for name in ["Accessibility","Accessibility","Screen Recording","Screen Recording"] {
            try click(welcome,"Open Settings for " + name)
        }
    }
    #expect(checks == 8)
    let prefix = "x-apple.systempreferences:com.apple.preference.security?Privacy_"
    let sequence = ["Accessibility","Accessibility","ScreenCapture","ScreenCapture"].map { prefix + $0 }
    #expect(panes == Array(repeating:sequence,count:8).flatMap { $0 })
}

@Test @MainActor func desktopCheckReflectsCurrentBuild() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    welcome.micStatus = { .authorized }
    var checks = 0
    var panes: [String] = []
    welcome.openSettings = { panes.append($0.absoluteString) }
    welcome.checkDesktop = { checks += 1; return (false,.needsTrust) }
    returnToWelcome(welcome)
    #expect(statuses(welcome,"Needs access") == 2)
    #expect(checks == 1 && panes.isEmpty)
    welcome.checkDesktop = { checks += 1; return (true,.listeningPending) }
    returnToWelcome(welcome)
    #expect(statuses(welcome,"Reopen app") == 1)
    try click(welcome,"Open Settings for Input Monitoring")
    #expect(checks == 2 && panes.count == 1)
    #expect(panes.first?.hasSuffix("Privacy_ListenEvent") == true)
    #expect(statuses(welcome,"Reopen app") == 1)
    welcome.checkDesktop = { checks += 1; return (true,.ready) }
    returnToWelcome(welcome)
    #expect(statuses(welcome,"Allowed") == 3)
    #expect(checks == 3 && panes.count == 1)
}

@Test @MainActor func onlyMicrophoneCanRequestOnce() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    var requests = 0, panes: [String] = []
    welcome.openSettings = { panes.append($0.absoluteString) }
    welcome.micStatus = { .notDetermined }
    var completion: (@MainActor @Sendable () -> Void)?
    welcome.requestMic = { requests += 1; completion = $0 }
    try click(welcome,"Open Settings for Microphone")
    try click(welcome,"Open Settings for Microphone")
    #expect(requests == 1 && panes.isEmpty)
    welcome.micStatus = { .denied }
    let finish = try #require(completion)
    finish()
    #expect(panes.isEmpty)
    try click(welcome,"Open Settings for Microphone")
    #expect(requests == 1 && panes.count == 1)
    #expect(panes.first?.hasSuffix("Privacy_Microphone") == true)
}

@Test @MainActor func microphoneCompletionWithoutDecisionOpensSettingsOnNextClick() throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    welcome.micStatus = { .notDetermined }
    var completion: (@MainActor @Sendable () -> Void)?
    var requests = 0, panes: [URL] = []
    welcome.requestMic = { requests += 1; completion = $0 }
    welcome.openSettings = { panes.append($0) }
    try click(welcome,"Open Settings for Microphone")
    let finish = try #require(completion)
    finish()
    #expect(panes.isEmpty)
    try click(welcome,"Open Settings for Microphone")
    #expect(requests == 1)
    #expect(panes.map(\.absoluteString) == ["x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"])
}

@Test(arguments:[false,true],[false,true]) @MainActor func denialPersistsUntilANewCheck(screen: Bool, control: Bool) throws {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{false}))
    welcome.micStatus = { .authorized }
    var checks = 0, panes: [URL] = []
    welcome.checkDesktop = { checks += 1; return (screen, control ? .ready : .needsTrust) }
    welcome.openSettings = { panes.append($0) }
    welcome.requestMic = { _ in Issue.record("Unexpected microphone enrollment") }
    for n in 1...2 {
        returnToWelcome(welcome)
        #expect(checks == n && panes.isEmpty)
        #expect(statuses(welcome,"Needs access") == (screen ? 0 : 1) + (control ? 0 : 1))
    }
    for name in ["Accessibility","Screen Recording"] {
        try click(welcome,"Open Settings for " + name)
        #expect(statuses(welcome,"Needs access") == (screen ? 0 : 1) + (control ? 0 : 1))
    }
    #expect(checks == 2 && panes.count == 2)
    welcome.checkDesktop = { checks += 1; return (true,.ready) }
    returnToWelcome(welcome)
    #expect(checks == 3 && panes.count == 2 && statuses(welcome,"Allowed") == 3)
    welcome.checkDesktop = { checks += 1; return (false,.needsTrust) }
    returnToWelcome(welcome)
    #expect(statuses(welcome,"Needs access") == 2 && checks == 4 && panes.count == 2)
}

@Test @MainActor func welcomeRefreshesOncePerFocus() throws {
    _ = NSApplication.shared
    var calls = 0
    let welcome = Welcome(credentials:AppCredentials(contains:{false}),checkDesktop:{
        calls += 1
        return (false,.needsTrust)
    })
    welcome.micStatus = { .authorized }
    #expect(welcome.needsSetupAtLaunch(welcomed:true))
    let controls = try #require(welcome.window.contentView).subviews.flatMap(\.subviews)
    let buttons = controls.compactMap { $0 as? NSButton }
    #expect(!buttons.contains { $0.title == "Check Access" })
    #expect(buttons.filter { $0.title == "Open Settings" }.count == 3)
    welcome.refreshForFocus()
    #expect(calls == 1 && statuses(welcome,"Needs access") == 2)
    returnToWelcome(welcome)
    #expect(calls == 2)
    welcome.windowWillClose(Notification(name:NSWindow.willCloseNotification,object:welcome.window))
    welcome.windowDidBecomeKey(Notification(name:NSWindow.didBecomeKeyNotification,object:welcome.window))
    #expect(calls == 2)
    welcome.refreshForFocus()
    #expect(calls == 3)
}

@Test @MainActor func revokedPermissionReopensSetupAtLaunch() {
    _ = NSApplication.shared
    let welcome = Welcome(credentials:AppCredentials(contains:{true}),checkDesktop:{ (true,.ready) })
    welcome.micStatus = { .authorized }
    #expect(!welcome.needsSetupAtLaunch(welcomed:true))
    welcome.checkDesktop = { (false,.ready) }
    #expect(welcome.needsSetupAtLaunch(welcomed:true))
    #expect(statuses(welcome,"Needs access") == 1)
}

@Test(arguments:[false,true],[false,true]) func postingPreflightGuardsTrustRead(post: Bool, trust: Bool) {
    var reads: [String] = []
    func trusted() -> Bool { reads.append("trust"); return trust }
    func listening() -> Bool { reads.append("listen"); return true }
    let access = InputAccess.check(canPost:post,trusted:trusted(),canListen:listening())
    #expect(reads == (post ? (trust ? ["trust","listen"] : ["trust"]) : []))
    #expect(access == (post && trust ? .ready : .needsTrust))
    #expect(InputAccess.check(canPost:true,trusted:true,canListen:false) == .listeningPending)
}

@Test @MainActor func lateMicGrantDoesNotRecheckDesktop() throws {
    _ = NSApplication.shared
    var reads = 0
    let welcome = Welcome(credentials:AppCredentials(contains:{false}),checkDesktop:{ reads += 1; return (true,.ready) })
    welcome.micStatus = { .notDetermined }
    var finish: (@MainActor @Sendable () -> Void)?
    welcome.requestMic = { finish = $0 }
    welcome.refreshForFocus()
    try click(welcome,"Open Settings for Microphone")
    welcome.windowDidResignKey(Notification(name:NSWindow.didResignKeyNotification))
    welcome.micStatus = { .authorized }
    let complete = try #require(finish)
    complete()
    #expect(reads == 1)
    welcome.refreshForFocus()
    #expect(reads == 2 && statuses(welcome,"Allowed") == 3)
    welcome.micStatus = { .restricted }
    var pane: URL?
    welcome.openSettings = { pane = $0 }
    try click(welcome,"Open Settings for Microphone")
    #expect(pane?.absoluteString.hasSuffix("Privacy_Microphone") == true)
}

@Test @MainActor func settingsReturnWithoutKeyResignRefreshesOnce() throws {
    _ = NSApplication.shared
    var checks = 0
    let welcome = Welcome(credentials:AppCredentials(contains:{false}),checkDesktop:{
        checks += 1
        return (checks > 1,.ready)
    })
    welcome.micStatus = { .authorized }
    welcome.openSettings = { _ in }
    welcome.refreshForFocus()
    try click(welcome,"Open Settings for Screen Recording")
    #expect(checks == 1 && statuses(welcome,"Needs access") == 1)
    // An accessory panel can stay visible while Settings has application focus.
    welcome.refreshForFocus()
    welcome.refreshForFocus()
    #expect(checks == 2 && statuses(welcome,"Allowed") == 3)
}
