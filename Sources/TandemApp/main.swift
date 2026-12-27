import AppKit
import TandemSession

@MainActor final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let controller = Controller()
    private var shortcut: HotKey { controller.shortcut }
    private let defaults = UserDefaults.standard
    private var item: NSStatusItem!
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.loadMemory()
        handleTerminationSignals(register: { number, handler in
            // Never call AppKit or post key releases from a POSIX signal handler.
            signal(number,SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal:number,queue:.main)
            source.setEventHandler { MainActor.assumeIsolated { handler() } }
            terminationSources.append(source)
            source.resume()
        },exit: { NSApp.terminate(nil) })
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
        if let test = AppTest(arguments:CommandLine.arguments) {
            Task { await test.perform(self) }
            return
        }
        #endif
        if Welcome.required(welcomed:defaults.bool(forKey:"welcomed"), hasKey:controller.credentials.available,
                            permissionsReady:Permission.allCases.allSatisfy(\.allowed)) { setup() }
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

    private func menu() {
        let m = NSMenu()
        @discardableResult func add(_ title: String, _ selector: Selector, to target: NSMenu? = nil,
                                    tag: Int = 0, checked: Bool = false) -> NSMenuItem {
            let row = (target ?? m).addItem(withTitle:title,action:selector,keyEquivalent:"")
            row.target = self
            row.tag = tag
            row.state = checked ? .on : .off
            return row
        }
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
    @objc private func setup() {
        if controller.busy { controller.stop(control:.settings) }
        controller.bubble.show(expanded:false)
        welcome.onDone = { [weak self] in self?.defaults.set(true,forKey:"welcomed") }
        welcome.show()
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
let delegate = App()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
