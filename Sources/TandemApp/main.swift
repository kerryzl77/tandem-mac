import AppKit
import AVFoundation
#if DEBUG
import TandemCapture
import TandemInput
import TandemLive
#endif
import TandemSession

@MainActor final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let controller = Controller()
    private var shortcut: HotKey { controller.shortcut }
    private let defaults = UserDefaults.standard
    private(set) var item: NSStatusItem!
    private var conflict = false
    lazy var welcome = Welcome(credentials:controller.credentials)
    private var terminationSources = [DispatchSourceSignal]()

    func handleTerminationSignals(register: (Int32, @escaping @MainActor () -> Void) -> Void,
                                  exit: @escaping @MainActor () -> Void) {
        for number in [SIGTERM, SIGINT] {
            register(number) { [weak self] in
                self?.stopForTermination()
                exit()
            }
        }
    }

    private func stopForTermination() {
        if controller.busy { controller.stop(control:.quit) }
    }

    #if DEBUG
    // The operator's covers sit at level 22 and would hide the window where the key is typed.
    // Settings and microphone questions would end the run.
    // No preference is written, so the owner's saved settings stay as they are.
    func confine(_ rehearsal: Rehearsal) {
        controller.rehearsal = rehearsal
        controller.bubble.savesPosition = false
        // The key is typed for this run. The saved one is neither read nor replaced. Set before `welcome` exists.
        controller.credentials = AppCredentials(contains:{ false },read:{ nil },write:{ _ in throw Failure("Not saved in a rehearsal.") })
        rehearsal.sessionOpen = { [weak self] in self?.controller.hasSession == true }
        rehearsal.stopSession = { [weak self] in
            self?.stopForTermination()
            self?.controller.credentials.forget()
        }
        welcome.window.level = Rehearsal.level
        welcome.saveButton.isHidden = true
        welcome.openSettings = { _ in }
        welcome.requestMic = { $0() }
        welcome.micStatus = { rehearsal.voice ? .authorized : .denied }     // Checked before the run was accepted.
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.loadMemory()
        handleTerminationSignals(register: { number, handler in
            // Never call AppKit or post key releases from a POSIX signal handler.
            signal(number,SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal:number,queue:.main)
            source.setEventHandler { MainActor.assumeIsolated { handler() } }
            terminationSources.append(source)
            source.resume()
        },exit: { [weak self] in
            #if DEBUG
            if let rehearsal = self?.controller.rehearsal { rehearsal.end(.aborted,"signal"); return }
            #endif
            NSApp.terminate(nil)
        })
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(installerQuit(_:)),
            name:Notification.Name("dev.tandem.app.installerQuit"),object:String(getpid()),
            suspensionBehavior:.deliverImmediately)
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName:Phase.idle.icon,accessibilityDescription:"Tandem")
        item.button?.toolTip = "Tandem"
        controller.bubble.start = { [weak self] in self?.begin(.bubble) }
        shortcut.fire = { [weak self] in self?.begin(.shortcut) }
        conflict = !shortcut.register(Shortcut(rawValue:defaults.integer(forKey:"shortcut")) ?? .control)
        menu()
        controller.needsSetup = { [weak self] in self?.setup() }
        controller.bubble.show(expanded:false)
        #if DEBUG
        if controller.rehearsal == nil, let test = AppTest(arguments:CommandLine.arguments) {
            Task { await test.perform(self) }
            return
        }
        #endif
        #if DEBUG
        controller.rehearsal?.start()
        #endif
        if welcome.needsSetupAtLaunch(welcomed:defaults.bool(forKey:"welcomed")) { setup() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        setup()
        return true
    }
    // Only the installer sends this PID-scoped request. Never veto system termination.
    @objc private func installerQuit(_ notification: Notification) {
        if canQuitForInstallation() { NSApp.terminate(nil) }
        else {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(notification.name.rawValue + "Busy"),object:String(getpid()),
                userInfo:nil,deliverImmediately:true)
        }
    }
    func canQuitForInstallation() -> Bool {
        guard controller.busy else { return true }
        controller.bubble.showQuitNotice()
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        stopForTermination()
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        stopForTermination()
        controller.credentials.forget()
    }

    func menu() {
        let m = NSMenu()
        @discardableResult func add(_ title: String, _ selector: Selector, to target: NSMenu? = nil,
                                    tag: Int = 0, checked: Bool = false) -> NSMenuItem {
            let row = (target ?? m).addItem(withTitle:title,action:selector,keyEquivalent:"")
            row.target = self
            row.tag = tag
            row.state = checked ? .on : .off
            return row
        }
        #if DEBUG
        if let confinement = controller.rehearsal?.confinement {
            m.addItem(withTitle:"Rehearsal: only " + confinement.title,action:nil,keyEquivalent:"")
            m.addItem(.separator())
            item.button?.title = " Rehearsal"
            item.button?.toolTip = "Tandem rehearsal: only " + confinement.title
            item.length = NSStatusItem.variableLength
            item.button?.imagePosition = .imageLeading
        }
        #endif
        let current = defaults.integer(forKey:"shortcut")
        add("Start or show Tandem",#selector(start))
        add("Stop",#selector(stop))
        m.addItem(.separator())
        add("Welcome & API Key…",#selector(setup))
        let keys = NSMenu()
        add(conflict ? "Shortcut unavailable • Choose another" : "Shortcut",#selector(start)).submenu = keys
        for key in Shortcut.allCases {
            add(key.title,#selector(changeKey),to:keys,tag:key.rawValue,checked:!conflict && key.rawValue == current)
        }
        add("Voice",#selector(toggle),checked:defaults.object(forKey:"voice") as? Bool ?? true)
        let effort = NSMenu()
        add("Reasoning Effort",#selector(start)).submenu = effort
        for value in ["Low","Medium","High"] {
            add(value,#selector(reason),to:effort,checked:value.lowercased() == (defaults.string(forKey:"effort") ?? "medium"))
        }
        let memory = NSMenu()
        add("Memory",#selector(start)).submenu = memory
        add("Remember Across Sessions",#selector(toggleMemory),to:memory,checked:Controller.memoryOn(defaults))
        add("Show What Is Remembered…",#selector(showMemory),to:memory)
        add("Edit or Remove Saved Items…",#selector(editMemory),to:memory)
        add("Erase All Memory…",#selector(eraseMemory),to:memory)
        m.addItem(.separator())
        add("Show Session Logs",#selector(logs))
        add("Quit Tandem",#selector(quit)).keyEquivalent = "q"
        #if DEBUG
        // The other rows change the owner's settings or memory, or open another app.
        if controller.rehearsal != nil {
            let kept = [#selector(start),#selector(stop),#selector(setup),#selector(quit)]
            for row in m.items where row.submenu != nil || row.action.map({ !kept.contains($0) }) == true { m.removeItem(row) }
        }
        #endif
        m.delegate = self
        item.menu = m
        // A crowded menu bar can hide status items behind the camera notch.
        controller.bubble.controlMenu = m.copy() as? NSMenu
        controller.bubble.controlMenu?.delegate = self
    }

    func menuWillOpen(_ menu: NSMenu) { controller.menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { controller.menuOpen = false }

    @objc private func changeKey(_ sender: NSMenuItem) {
        if let choice = Shortcut(rawValue:sender.tag), shortcut.register(choice) {
            conflict = false
            defaults.set(sender.tag,forKey:"shortcut")
        } else { conflict = true; NSSound.beep() }
        menu()
    }
    @objc private func toggle() {
        if controller.busy { controller.stop(control:.settings) }
        defaults.set(!(defaults.object(forKey:"voice") as? Bool ?? true),forKey:"voice")
        menu()
    }
    @objc private func reason(_ sender: NSMenuItem) {
        defaults.set(sender.title.lowercased(),forKey:"effort")
        menu()
    }
    @objc func setup() {
        if controller.busy { controller.stop(control:.settings) }
        controller.bubble.show(expanded:false)
        welcome.onDone = { [weak self] in self?.defaults.set(true,forKey:"welcomed") }
        #if DEBUG
        if controller.rehearsal != nil { welcome.onDone = {} }
        #endif
        welcome.show()
        #if DEBUG
        if controller.rehearsal != nil, let area = controller.bubble.home.screen?.visibleFrame {
            let size = welcome.window.frame.size
            welcome.window.setFrameOrigin(.init(x:area.midX - size.width / 2,y:area.midY - size.height / 2))
        }
        #endif
    }
    // A change applies to the next session. The running one keeps its tools.
    private func tell(_ title: String, _ text: String) {
        let note = NSAlert()
        note.messageText = title
        note.informativeText = text
        note.runModal()
    }
    @objc private func toggleMemory() {
        let on = !Controller.memoryOn(defaults)
        if let problem = controller.setMemory(on) { tell("Memory was not changed",problem); return }
        defaults.set(on,forKey:"memory")
        menu()
    }
    @objc private func showMemory() { tell("Saved on this Mac",controller.memorySummary()) }
    // The saved file is plain text. Change a line to edit it, delete a line's entry to forget it.
    // Tandem reads the file again before the next session and before each save.
    @objc private func editMemory() {
        guard let file = controller.memory?.file, FileManager.default.fileExists(atPath:file.path) else {
            tell("Nothing is saved yet","Tandem has no saved notes or task summaries on this Mac.")
            return
        }
        let editor = URL(fileURLWithPath:"/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([file],withApplicationAt:editor,configuration:NSWorkspace.OpenConfiguration())
    }
    @objc private func eraseMemory() {
        let ask = NSAlert()
        ask.messageText = "Erase all saved memory?"
        ask.informativeText = "This deletes every saved note and task summary on this Mac. It cannot be undone."
        ask.addButton(withTitle:"Erase")
        ask.addButton(withTitle:"Cancel")
        guard ask.runModal() == .alertFirstButtonReturn else { return }
        if let problem = controller.eraseMemory() { tell("Memory was not erased",problem) }
        else { tell("Memory erased","Every saved note and task summary on this Mac was deleted.") }
    }
    @objc private func logs() {
        try? FileManager.default.createDirectory(at:Controller.logs,withIntermediateDirectories:true)
        NSWorkspace.shared.open(Controller.logs)
    }
    @objc private func start() { begin(.menu) }
    private func begin(_ control: Loop.StartControl) {
        guard !welcome.saveFailed, welcome.key.stringValue.isEmpty else { setup(); return }
        welcome.window.orderOut(nil)
        controller.open(control:control)
    }
    @objc private func stop() { controller.stop(control:.menu) }
    @objc private func quit() { NSApp.terminate(nil) }
}

let application = NSApplication.shared
AppWindow.onScreen = true
#if DEBUG
// The capture check: no controller, key, network, microphone or menu exists in this launch. Never returns.
// The hosted check starts the app with "--m3 preflight", which AppTest answers.
if !(CommandLine.arguments.count == 4 && Array(CommandLine.arguments[1...2]) == ["--m3","preflight"]),
   CommandLine.arguments.dropFirst().contains(where:{ $0.lowercased().contains("preflight") }) {
    CaptureProbe.preflightAndExit { data in
        let list = try Confinement.read(data,machine:Desktop())
        return { let capture = Capture(); capture.confinement = list; return capture }
    }
}
// Decided before App, its controller or any setting exists. A slip in the argument never runs open.
private var rehearsal: Rehearsal?
do {
    if let list = try Confinement.requested(CommandLine.arguments) {
        rehearsal = try Rehearsal(list:list,machine:Desktop(),permitted:{
            Permission.screen.allowed && InputAccess.current == .ready      // Reads only. Asks for nothing.
        },microphone:{
            Permission.mic.allowed && AVCaptureDevice.default(for:.audio) != nil
        },passed:{ data in
            try CaptureProbe.requirePass(for:data,at:list)
            return CaptureProbe.LiveDesktop(try .read(data)).rehearsalLoss
        })
    }
} catch {
    FileHandle.standardError.write(Data((String(describing:error) + "\n").utf8))
    exit(Rehearsal.Stage.refused.code)
}
#endif
let delegate = App()
#if DEBUG
if let rehearsal { delegate.confine(rehearsal) }
#endif
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
