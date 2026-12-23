import AppKit
import AVFoundation
import TandemLive

// A newly granted Accessibility switch can take effect before both event
// checks pass. Keep the session gated, but explain what is still pending.
enum InputAccess {
    case needsTrust, postingPending, listeningPending, ready

    init(trusted: Bool, canPost: Bool, canListen: Bool) {
        if !trusted { self = .needsTrust }
        else if !canPost { self = .postingPending }
        else if !canListen { self = .listeningPending }
        else { self = .ready }
    }

    static var current: Self {
        guard AXIsProcessTrusted() else { return .needsTrust }
        return Self(trusted:true,canPost:CGPreflightPostEventAccess(),canListen:CGPreflightListenEventAccess())
    }

    var title: String { self == .listeningPending ? "Input Monitoring" : "Accessibility" }
    var pane: String { self == .listeningPending ? "ListenEvent" : "Accessibility" }
    var restartHint: String? {
        switch self {
        case .listeningPending: "Accessibility is on. Quit and reopen Tandem before changing Input Monitoring. Quitting clears a temporary key."
        case .postingPending: "Accessibility is on. Quit and reopen Tandem to refresh input control. Quitting clears a temporary key."
        default: nil
        }
    }
}

@MainActor enum Permission: Int, CaseIterable {
    case mic, screen, input
    var title: String { ["Microphone","Screen Recording","Accessibility"][rawValue] }
    var icon: String { ["mic","display","accessibility"][rawValue] }
    var allowed: Bool {
        switch self {
        case .mic: AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        case .screen: CGPreflightScreenCaptureAccess()
        case .input: InputAccess.current == .ready
        }
    }
    func request(prompt: Bool, input: InputAccess) {
        if prompt && self == .mic && AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.audio) { _ in }
            return
        }
        if prompt && self == .screen && !allowed { _ = CGRequestScreenCaptureAccess() }
        if prompt && self == .input && !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
        }
        let pane = switch self {
        case .mic: "Microphone"
        case .screen: "ScreenCapture"
        case .input: input.pane
        }
        NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!)
    }
}

// An accessory app has no Edit menu to route these shortcuts. Let the
// secure field editor handle text insertion and selection directly.
@MainActor final class WelcomeWindow: NSPanel {
    weak var credential: NSSecureTextField?
    var pasteText: (NSTextView) -> Void = { $0.paste(nil) }

    // Menu-bar apps lack a standard Edit menu. Some users also have
    // macOS set to tab only between text fields.
    func moveFocus(backward: Bool) {
        guard let credential else { return }
        let start = (firstResponder as? NSButton) ?? (credential as NSView)
        var current: NSView? = start
        repeat {
            current = backward ? current?.previousKeyView : current?.nextKeyView
            guard let control = current as? NSControl else { break }
            if control.isEnabled && !control.isHidden && makeFirstResponder(control) { return }
        } while current !== start
        makeFirstResponder(credential)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            if event.keyCode == 48 {
                moveFocus(backward:event.modifierFlags.contains(.shift))
                return
            }
            if [36,49].contains(event.keyCode), let button = firstResponder as? NSButton {
                if !event.isARepeat { button.performClick(nil) }
                return
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command,.option,.control,.shift]) == .command,
              let editor = credential?.currentEditor() as? NSTextView, firstResponder === editor
        else { return super.performKeyEquivalent(with:event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "v": pasteText(editor)
        case "c", "x": return true // Keep secure text out of the clipboard.
        default: return super.performKeyEquivalent(with:event)
        }
        return true
    }
}

@MainActor final class Welcome: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    let window = WelcomeWindow(contentRect:NSRect(x:0,y:0,width:558,height:646),styleMask:[.titled,.closable],
                          backing:.buffered,defer:false)
    let key = NSSecureTextField()
    private var rows: [NSTextField] = []
    private var displayedInput: InputAccess = .needsTrust
    private var inputTitle: NSTextField!
    private var inputButton: NSButton!
    private(set) var status: NSTextField!
    private(set) var storageStatus: NSTextField!
    private(set) var doneButton: NSButton!
    private(set) var saveButton: NSButton!
    private(set) var temporaryButton: NSButton!
    private(set) var testButton: NSButton!
    private let credentials: AppCredentials
    private var accepted: String?
    private var revision = 0
    private var testing = false
    private var operation: Task<Void,Never>?
    private var accessHint: NSTextField!
    private var refreshTask: Task<Void,Never>?
    var onDone: () -> Void = {}
    static func required(welcomed: Bool, hasKey: Bool, permissionsReady: Bool) -> Bool {
        !welcomed || !hasKey || !permissionsReady
    }

    init(credentials: AppCredentials = AppCredentials()) {
        self.credentials = credentials
        super.init()
        window.delegate = self
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isRestorable = false
        key.delegate = self
        key.isAutomaticTextCompletionEnabled = false
        key.usesSingleLineMode = true
        key.lineBreakMode = .byClipping
        key.cell?.isScrollable = true
        window.credential = key
        window.isReleasedWhenClosed = false
        window.title = "Tandem"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named:.aqua)
        window.backgroundColor = NSColor(rgb:0xF5F6FA)
        window.center()
        let v = window.contentView!
        v.fill(window.backgroundColor,radius:0)
        let mark = v.place(NSView(),30,580,48,48)
        mark.fill(.tandem,radius:15)
        mark.symbol("circle.lefthalf.filled.inverse",x:7,y:7,size:34,color:.white)
        v.label("Welcome to Tandem",91,585,425,27,.bold)
        v.label("Mic audio and screen video go to OpenAI while a session is open.",30,551,508,14,.regular,.secondaryInk)
        v.label("After Gatekeeper, recheck Screen Recording and Accessibility.",
                30,527,508,13,.regular,.secondaryInk)

        let credentials = v.place(NSView(),26,326,506,186)
        credentials.fill(.white,radius:16)
        credentials.label("OpenAI API key",18,148,400,15,.semibold)
        credentials.place(key,20,108,275,32)
        key.controlSize = .large
        key.placeholderString = "Paste your key"
        key.toolTip = "⌘A selects all. ⌘V pastes. Copy and Cut are disabled for this secure field."
        key.setAccessibilityLabel("OpenAI API key")
        testButton = credentials.button("Test key",self,#selector(test),301,104,91)
        saveButton = credentials.button("Save key",self,#selector(save),395,104,99)
        testButton.bezelColor = .tandem
        status = credentials.label("",18,81,470,13,.medium,.secondaryInk)
        credentials.place(NSBox(),18,67,470,1).boxType = .separator
        temporaryButton = credentials.button("Use for this session",self,#selector(useTemporary),300,14,194)
        storageStatus = credentials.label("",18,9,276,13,.regular,.secondaryInk)
        storageStatus.lineBreakMode = .byWordWrapping
        storageStatus.maximumNumberOfLines = 3
        storageStatus.setFrameSize(NSSize(width:276,height:49))
        var traversal: [NSView] = [key,testButton,saveButton,temporaryButton]
        let access = v.place(NSView(),26,93,506,213)
        access.fill(.white,radius:16)
        access.label("Mac permissions",18,173,455,15,.semibold)
        for p in Permission.allCases {
            let y = CGFloat(121 - p.rawValue*52)
            access.symbol(p.icon,x:20,y:y+4,size:24,color:.tandem)
            let title = access.label(p.title,54,y+5,171,14,.medium)
            rows.append(access.label("",230,y+5,113,13,.medium))
            let button = access.button("Open Settings",self,#selector(grant),348,y-4,141)
            if p == .input { inputTitle = title; inputButton = button }
            button.tag = p.rawValue
            button.setAccessibilityLabel("Open Settings for " + p.title)
            traversal.append(button)
            if p != .input { access.place(NSBox(),54,y-12,429,1).boxType = .separator }
        }
        accessHint = v.label("",30,20,372,13,.regular,.secondaryInk)
        accessHint.lineBreakMode = .byWordWrapping
        accessHint.maximumNumberOfLines = 3
        accessHint.setFrameSize(NSSize(width:372,height:58))
        doneButton = v.button("Done",self,#selector(done),420,36,112)
        traversal.append(doneButton)
        window.autorecalculatesKeyViewLoop = false
        for (index,view) in traversal.enumerated() { view.nextKeyView = traversal[(index+1) % traversal.count] }
        window.initialFirstResponder = key
        updateCredentialStatus()
        refresh()
    }

    func show() {
        refresh()
        updateCredentialStatus()
        if !window.isVisible || !window.isOnActiveSpace { window.center() }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(key)
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while let self, window.isVisible && !Task.isCancelled {
                refresh()
                try? await Task.sleep(for:.seconds(1))
            }
        }
    }
    func refresh(input: InputAccess = .current) {
        displayedInput = input
        inputTitle.stringValue = input.title
        inputButton.setAccessibilityLabel("Open Settings for " + input.title)
        var ready = true
        for p in Permission.allCases {
            let row = rows[p.rawValue], ok = p == .input ? input == .ready : p.allowed
            ready = ready && ok
            row.stringValue = ok ? "Allowed" : "Needs access"
            if p == .input && input.restartHint != nil { row.stringValue = "Reopen app" }
            row.textColor = ok ? .init(rgb:0x00786F) : .init(rgb:0x994A00)
        }
        accessHint.stringValue = input.restartHint ?? Self.permissionHint(ready:ready)
    }

    static func permissionHint(ready: Bool) -> String {
        ready ? "Click the bubble to start. Right-click it for settings."
              : "For Microphone, turn Tandem off and on, then reopen it.\nFor Screen Recording or Accessibility, remove only Tandem (−), add this copy (+), then reopen it."
    }

    private var requested: Set<Permission> = []
    @objc private func grant(_ sender: NSButton) {
        guard let permission = Permission(rawValue:sender.tag) else { return }
        permission.request(prompt:requested.insert(permission).inserted,input:displayedInput)
    }
    private var entry: String { key.stringValue.trimmingCharacters(in:.whitespacesAndNewlines) }
    private(set) var saveFailed = false
    private var verified: Bool { !entry.isEmpty && accepted == entry }

    func controlTextDidChange(_ obj: Notification) {
        revision += 1
        accepted = nil
        status.stringValue = ""
        updateButtons()
    }

    private func updateButtons() {
        testButton.isEnabled = !testing
        saveButton.isEnabled = !testing && verified
        temporaryButton.isEnabled = !testing && verified
        doneButton.isEnabled = !testing && !saveFailed && entry.isEmpty
        for button in [testButton!, temporaryButton!, doneButton!] {
            button.bezelColor = button.isEnabled ? .tandem : nil
        }
    }

    func updateCredentialStatus() {
        if !saveFailed {
            storageStatus.textColor = .secondaryInk
            if credentials.usingTemporary {
                storageStatus.stringValue = "Using key for this session, not saved."
            } else if credentials.available {
                storageStatus.stringValue = "Saved in Keychain."
            } else {
                storageStatus.stringValue = "An API key is needed. Test it, then save it or use it until you quit."
            }
        }
        updateButtons()
    }

    private func clearEntry() {
        revision += 1
        accepted = nil
        key.stringValue = ""
        status.stringValue = ""
        testing = false
        operation?.cancel()
        operation = nil
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        clearEntry()
    }

    @objc func useTemporary() {
        guard verified, !testing, let accepted else { return }
        credentials.useUntilQuit(accepted)
        saveFailed = false
        clearEntry()
        updateCredentialStatus()
    }

    @objc func save() {
        guard verified, !testing, let accepted else { return }
        do {
            try credentials.persist(accepted)
            saveFailed = false
            clearEntry()
            updateCredentialStatus()
        } catch {
            saveFailed = true
            storageStatus.textColor = Phase.error.color
            if let error = error as? Vault.Status {
                storageStatus.stringValue = "Your Mac's login keychain refused the save, code \(error.code)"
            } else {
                storageStatus.stringValue = "Your Mac's login keychain refused the save."
            }
            updateButtons()
        }
    }

    func completeTest(_ token: String, code: Int, error: Int? = nil) {
        testing = false
        let valid = code == 200
        accepted = valid && !entry.isEmpty && entry == token ? token : nil
        status.textColor = valid ? NSColor(rgb:0x00786F) : Phase.error.color
        if valid { status.stringValue = "Key accepted." }
        else if code == 401 || code == 403 { status.stringValue = "Key rejected (HTTP \(code))." }
        else if let error { status.stringValue = "Connection failed (\(error))." }
        else { status.stringValue = "Key test failed (HTTP \(code))." }
        updateButtons()
    }

    @objc private func test() {
        guard !testing else { return }
        guard !entry.isEmpty || credentials.available else {
            status.textColor = Phase.error.color
            status.stringValue = "Paste an API key to test it."
            window.makeFirstResponder(key)
            return
        }
        do {
            guard let token = try entry.isEmpty ? credentials.current() : entry, !token.isEmpty else {
                throw Failure("Paste an API key to test it.")
            }
            var request = URLRequest(url:URL(string:"https://api.openai.com/v1/models")!,timeoutInterval:12)
            request.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
            testing = true
            accepted = nil
            updateButtons()
            status.textColor = .secondaryInk
            status.stringValue = "Testing…"
            let start = revision
            operation = Task {
                let client = URLSession(configuration:.ephemeral)
                defer { client.invalidateAndCancel() }
                var code = 0, failure: Int?
                do {
                    let (_, response) = try await client.data(for:request)
                    code = (response as? HTTPURLResponse)?.statusCode ?? 0
                } catch { failure = (error as NSError).code }
                guard !Task.isCancelled else { return }
                guard revision == start else {
                    testing = false
                    updateButtons()
                    return
                }
                completeTest(token,code:code,error:failure)
            }
        } catch {
            status.textColor = Phase.error.color
            status.stringValue = String(describing:error)
        }
    }
    @objc private func done() {
        guard doneButton.isEnabled else { return }
        window.close()
        onDone()
    }
}
